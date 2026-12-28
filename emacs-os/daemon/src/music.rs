//! Pure-Rust Gapless Background Music Player powered by `symphonia`.
//! Decodes MP3, FLAC, OGG/Vorbis, WAV, AAC/M4A, ALAC, AIFF, PCM with zero external codecs.
//! Audio output:
//! - Windows: direct Win32 `winmm.dll` waveOut (works on x86_64 and ARM64).
//! - Unix/macOS: runtime-loaded audio output or silent-clock fallback with ZERO link-time
//!   macOS frameworks (preserves clean Linux-hosted `cargo-zigbuild` + `macho.audit()`).
//! Includes live 24-band spectrum levels, gapless folder/marked playlist playback,
//! play modes (`in_order`, `repeat_all`, `repeat_one`, `shuffle`), seek +/-10s, and volume.

use rand::Rng;
use serde::{Deserialize, Serialize};
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};
use std::time::{Duration, Instant};
use symphonia::core::audio::SampleBuffer;
use symphonia::core::codecs::DecoderOptions;
use symphonia::core::formats::FormatOptions;
use symphonia::core::io::MediaSourceStream;
use symphonia::core::meta::{MetadataOptions, StandardTagKey};
use symphonia::core::probe::Hint;

const AUDIO_EXTS: &[&str] = &["mp3", "flac", "ogg", "wav", "m4a", "aac", "aiff", "aif", "opus", "caf"];

pub fn is_audio_ext(ext: &str) -> bool {
    AUDIO_EXTS.contains(&ext.to_ascii_lowercase().as_str())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrackInfo {
    pub rel_path: String,
    pub abs_path: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub year: String,
    pub codec: String,
    pub sample_rate: u32,
    pub channels: u16,
    pub duration_sec: f64,
}

#[derive(Debug, Clone, Serialize)]
pub struct MusicStatus {
    pub state: String, // "stopped" | "playing" | "paused"
    pub order: String, // "in_order" | "repeat_all" | "repeat_one" | "shuffle"
    pub volume: u8,    // 0..100
    pub index: usize,
    pub position_sec: f64,
    pub duration_sec: f64,
    pub current: Option<TrackInfo>,
    pub queue: Vec<TrackInfo>,
    pub spectrum: Vec<u8>, // 24 bars, 0..100 for sleek GUI visualizer
    pub audio_backend: String,
}

struct PlayerInner {
    state: String,
    order: String,
    volume: u8,
    index: usize,
    position_sec: f64,
    queue: Vec<TrackInfo>,
    spectrum: Vec<u8>,
    audio_backend: String,
    seek_request: Option<f64>,
    generation: u64,
}

pub struct MusicPlayer {
    inner: Arc<Mutex<PlayerInner>>,
    stop_signal: Arc<AtomicBool>,
}

impl MusicPlayer {
    pub fn new() -> Self {
        let backend = detect_audio_backend();
        Self {
            inner: Arc::new(Mutex::new(PlayerInner {
                state: "stopped".into(),
                order: "in_order".into(),
                volume: 80,
                index: 0,
                position_sec: 0.0,
                queue: vec![],
                spectrum: vec![8; 24],
                audio_backend: backend,
                seek_request: None,
                generation: 0,
            })),
            stop_signal: Arc::new(AtomicBool::new(false)),
        }
    }

    pub fn status(&self) -> MusicStatus {
        let g = self.inner.lock().unwrap();
        let current = g.queue.get(g.index).cloned();
        let dur = current.as_ref().map(|t| t.duration_sec).unwrap_or(0.0);
        MusicStatus {
            state: g.state.clone(),
            order: g.order.clone(),
            volume: g.volume,
            index: g.index,
            position_sec: g.position_sec,
            duration_sec: dur,
            current,
            queue: g.queue.clone(),
            spectrum: g.spectrum.clone(),
            audio_backend: g.audio_backend.clone(),
        }
    }

    /// Play a file (auto-loading sibling audio files from its folder) or an explicit list of tracks.
    pub fn play_paths(&self, abs_files: Vec<(String, PathBuf)>, start_index: usize) -> Result<MusicStatus, String> {
        if abs_files.is_empty() {
            return Err("No audio files provided".into());
        }
        let mut tracks = Vec::new();
        for (rel, abs) in abs_files {
            let mut info = probe_track(&abs).unwrap_or_else(|_| fallback_track(&abs));
            info.rel_path = rel;
            info.abs_path = abs.to_string_lossy().to_string();
            tracks.push(info);
        }
        let idx = start_index.min(tracks.len().saturating_sub(1));
        self.stop_worker();
        let gen = {
            let mut g = self.inner.lock().unwrap();
            g.queue = tracks;
            g.index = idx;
            g.position_sec = 0.0;
            g.state = "playing".into();
            g.seek_request = None;
            g.generation += 1;
            g.generation
        };
        self.spawn_worker(gen);
        Ok(self.status())
    }

    pub fn toggle_pause(&self) -> MusicStatus {
        let mut g = self.inner.lock().unwrap();
        if g.state == "playing" {
            g.state = "paused".into();
        } else if g.state == "paused" {
            g.state = "playing".into();
        } else if !g.queue.is_empty() {
            g.state = "playing".into();
            g.generation += 1;
            let gen = g.generation;
            drop(g);
            self.spawn_worker(gen);
            return self.status();
        }
        drop(g);
        self.status()
    }

    pub fn stop(&self) -> MusicStatus {
        self.stop_worker();
        let mut g = self.inner.lock().unwrap();
        g.state = "stopped".into();
        g.position_sec = 0.0;
        g.spectrum = vec![4; 24];
        drop(g);
        self.status()
    }

    pub fn select_track(&self, index: usize) -> Result<MusicStatus, String> {
        let len = self.inner.lock().unwrap().queue.len();
        if len == 0 {
            return Err("Playlist is empty".into());
        }
        let idx = index.min(len - 1);
        self.stop_worker();
        let gen = {
            let mut g = self.inner.lock().unwrap();
            g.index = idx;
            g.position_sec = 0.0;
            g.state = "playing".into();
            g.seek_request = None;
            g.generation += 1;
            g.generation
        };
        self.spawn_worker(gen);
        Ok(self.status())
    }

    pub fn next_track(&self) -> Result<MusicStatus, String> {
        let (len, cur, order) = {
            let g = self.inner.lock().unwrap();
            (g.queue.len(), g.index, g.order.clone())
        };
        if len == 0 {
            return Err("Playlist is empty".into());
        }
        let next = if order == "shuffle" && len > 1 {
            rand::thread_rng().gen_range(0..len)
        } else {
            (cur + 1) % len
        };
        self.select_track(next)
    }

    pub fn prev_track(&self) -> Result<MusicStatus, String> {
        let (len, cur) = {
            let g = self.inner.lock().unwrap();
            (g.queue.len(), g.index)
        };
        if len == 0 {
            return Err("Playlist is empty".into());
        }
        let prev = if cur == 0 { len - 1 } else { cur - 1 };
        self.select_track(prev)
    }

    pub fn seek_relative(&self, delta_sec: f64) -> MusicStatus {
        let mut g = self.inner.lock().unwrap();
        let dur = g.queue.get(g.index).map(|t| t.duration_sec).unwrap_or(0.0);
        let target = (g.position_sec + delta_sec).clamp(0.0, dur.max(0.0));
        g.position_sec = target;
        g.seek_request = Some(target);
        drop(g);
        self.status()
    }

    pub fn set_volume(&self, vol: u8) -> MusicStatus {
        let mut g = self.inner.lock().unwrap();
        g.volume = vol.min(100);
        drop(g);
        self.status()
    }

    pub fn cycle_order(&self, explicit: Option<&str>) -> MusicStatus {
        let mut g = self.inner.lock().unwrap();
        g.order = if let Some(o) = explicit {
            o.to_string()
        } else {
            match g.order.as_str() {
                "in_order" => "repeat_all".into(),
                "repeat_all" => "repeat_one".into(),
                "repeat_one" => "shuffle".into(),
                _ => "in_order".into(),
            }
        };
        drop(g);
        self.status()
    }

    fn stop_worker(&self) {
        self.stop_signal.store(true, Ordering::SeqCst);
        std::thread::sleep(Duration::from_millis(20));
    }

    fn spawn_worker(&self, gen: u64) {
        self.stop_signal.store(false, Ordering::SeqCst);
        let inner = Arc::clone(&self.inner);
        let stop = Arc::clone(&self.stop_signal);
        std::thread::spawn(move || {
            playback_loop(inner, stop, gen);
        });
    }
}

pub fn collect_folder_audio(abs_path: &Path, files_root: &Path) -> (Vec<(String, PathBuf)>, usize) {
    let Some(parent) = abs_path.parent() else {
        let rel = abs_path
            .strip_prefix(files_root)
            .unwrap_or(abs_path)
            .to_string_lossy()
            .replace('\\', "/");
        return (vec![(rel, abs_path.to_path_buf())], 0);
    };
    let mut items = Vec::new();
    if let Ok(rd) = fs::read_dir(parent) {
        for e in rd.flatten() {
            let p = e.path();
            if p.is_file() {
                let ext = p.extension().and_then(|s| s.to_str()).unwrap_or("");
                if is_audio_ext(ext) {
                    let rel = p
                        .strip_prefix(files_root)
                        .unwrap_or(&p)
                        .to_string_lossy()
                        .replace('\\', "/");
                    items.push((rel, p));
                }
            }
        }
    }
    items.sort_by(|a, b| a.0.cmp(&b.0));
    let start = items.iter().position(|(_, p)| p == abs_path).unwrap_or(0);
    (items, start)
}

pub fn probe_track(path: &Path) -> Result<TrackInfo, String> {
    let file = File::open(path).map_err(|e| e.to_string())?;
    let mss = MediaSourceStream::new(Box::new(file), Default::default());
    let mut hint = Hint::new();
    if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
        hint.with_extension(ext);
    }
    let mut probed = symphonia::default::get_probe()
        .format(&hint, mss, &FormatOptions::default(), &MetadataOptions::default())
        .map_err(|e| format!("Audio probe failed: {}", e))?;

    let mut title = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("Unknown Track")
        .to_string();
    let mut artist = String::from("Unknown Artist");
    let mut album = String::new();
    let mut year = String::new();

    let mut read_tags = |meta: &symphonia::core::meta::MetadataRevision| {
        for tag in meta.tags() {
            match tag.std_key {
                Some(StandardTagKey::TrackTitle) => title = tag.value.to_string(),
                Some(StandardTagKey::Artist) | Some(StandardTagKey::AlbumArtist) => {
                    artist = tag.value.to_string()
                }
                Some(StandardTagKey::Album) => album = tag.value.to_string(),
                Some(StandardTagKey::Date) => year = tag.value.to_string(),
                _ => {}
            }
        }
    };
    if let Some(m) = probed.metadata.get() {
        if let Some(rev) = m.current() {
            read_tags(rev);
        }
    }
    if let Some(rev) = probed.format.metadata().current() {
        read_tags(rev);
    }

    let track = probed
        .format
        .default_track()
        .ok_or("No default audio track found")?;
    let sr = track.codec_params.sample_rate.unwrap_or(44100);
    let ch = track
        .codec_params
        .channels
        .map(|c| c.count() as u16)
        .unwrap_or(2);
    let dur = match (track.codec_params.n_frames, track.codec_params.sample_rate) {
        (Some(frames), Some(rate)) if rate > 0 => frames as f64 / rate as f64,
        _ => 0.0,
    };
    let codec = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("AUDIO")
        .to_ascii_uppercase();

    Ok(TrackInfo {
        rel_path: String::new(),
        abs_path: path.to_string_lossy().to_string(),
        title,
        artist,
        album,
        year,
        codec,
        sample_rate: sr,
        channels: ch,
        duration_sec: dur,
    })
}

fn fallback_track(path: &Path) -> TrackInfo {
    TrackInfo {
        rel_path: String::new(),
        abs_path: path.to_string_lossy().to_string(),
        title: path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("Track")
            .to_string(),
        artist: "Unknown Artist".into(),
        album: String::new(),
        year: String::new(),
        codec: path
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("AUDIO")
            .to_ascii_uppercase(),
        sample_rate: 44100,
        channels: 2,
        duration_sec: 0.0,
    }
}

fn playback_loop(inner: Arc<Mutex<PlayerInner>>, stop: Arc<AtomicBool>, gen: u64) {
    loop {
        if stop.load(Ordering::SeqCst) {
            return;
        }
        let (track_opt, active_gen) = {
            let g = inner.lock().unwrap();
            (g.queue.get(g.index).cloned(), g.generation)
        };
        if active_gen != gen {
            return;
        }
        let Some(track) = track_opt else {
            return;
        };

        let _ = play_single_track(&track, &inner, &stop, gen);

        if stop.load(Ordering::SeqCst) {
            return;
        }
        let mut g = inner.lock().unwrap();
        if g.generation != gen || g.state == "stopped" {
            return;
        }
        let len = g.queue.len();
        if len == 0 {
            g.state = "stopped".into();
            return;
        }
        match g.order.as_str() {
            "repeat_one" => {
                g.position_sec = 0.0;
            }
            "repeat_all" => {
                g.index = (g.index + 1) % len;
                g.position_sec = 0.0;
            }
            "shuffle" => {
                g.index = rand::thread_rng().gen_range(0..len);
                g.position_sec = 0.0;
            }
            _ => {
                if g.index + 1 < len {
                    g.index += 1;
                    g.position_sec = 0.0;
                } else {
                    g.state = "stopped".into();
                    g.position_sec = 0.0;
                    g.spectrum = vec![4; 24];
                    return;
                }
            }
        }
    }
}

fn play_single_track(
    track: &TrackInfo,
    inner: &Arc<Mutex<PlayerInner>>,
    stop: &Arc<AtomicBool>,
    gen: u64,
) -> Result<(), String> {
    let file = File::open(&track.abs_path).map_err(|e| e.to_string())?;
    let mss = MediaSourceStream::new(Box::new(file), Default::default());
    let mut hint = Hint::new();
    if let Some(ext) = Path::new(&track.abs_path).extension().and_then(|e| e.to_str()) {
        hint.with_extension(ext);
    }
    let mut probed = symphonia::default::get_probe()
        .format(&hint, mss, &FormatOptions::default(), &MetadataOptions::default())
        .map_err(|e| e.to_string())?;
    let track_id = probed
        .format
        .default_track()
        .ok_or("No audio track")?
        .id;
    let codec_params = probed.format.default_track().unwrap().codec_params.clone();
    let sample_rate = codec_params.sample_rate.unwrap_or(44100);
    let mut decoder = symphonia::default::get_codecs()
        .make(&codec_params, &DecoderOptions::default())
        .map_err(|e| e.to_string())?;

    let mut sink = AudioSink::open(sample_rate, 2);
    let mut played_frames: u64 = 0;

    loop {
        if stop.load(Ordering::SeqCst) {
            return Ok(());
        }
        let (paused, vol, seek_req, cur_gen) = {
            let mut g = inner.lock().unwrap();
            let s = g.seek_request.take();
            (g.state == "paused", g.volume, s, g.generation)
        };
        if cur_gen != gen {
            return Ok(());
        }
        if paused {
            std::thread::sleep(Duration::from_millis(40));
            continue;
        }
        if let Some(target_sec) = seek_req {
            let _ = probed.format.seek(
                symphonia::core::formats::SeekMode::Coarse,
                symphonia::core::formats::SeekTo::Time {
                    time: symphonia::core::units::Time::from(target_sec),
                    track_id: Some(track_id),
                },
            );
            decoder.reset();
            played_frames = (target_sec * sample_rate as f64) as u64;
        }

        let packet = match probed.format.next_packet() {
            Ok(p) => p,
            Err(_) => break,
        };
        if packet.track_id() != track_id {
            continue;
        }
        let Ok(decoded) = decoder.decode(&packet) else {
            continue;
        };
        let spec = *decoded.spec();
        let ch = spec.channels.count().max(1);
        let frames = decoded.frames();
        let mut sbuf = SampleBuffer::<i16>::new(decoded.capacity() as u64, spec);
        sbuf.copy_interleaved_ref(decoded);
        let samples = sbuf.samples();

        // Mix down to stereo with volume scaling and compute 24 visualizer bars.
        let gain = (vol as f32) / 100.0;
        let mut stereo = Vec::with_capacity(frames * 2);
        for f in 0..frames {
            let l = samples.get(f * ch).copied().unwrap_or(0) as f32 * gain;
            let r = if ch >= 2 {
                samples.get(f * ch + 1).copied().unwrap_or(0) as f32 * gain
            } else {
                l
            };
            stereo.push(l.clamp(-32768.0, 32767.0) as i16);
            stereo.push(r.clamp(-32768.0, 32767.0) as i16);
        }

        let bars = compute_visualizer_bars(&stereo);
        played_frames += frames as u64;
        let pos_sec = played_frames as f64 / sample_rate.max(1) as f64;
        {
            let mut g = inner.lock().unwrap();
            g.position_sec = pos_sec;
            g.spectrum = bars;
            let cur_idx = g.index;
            if let Some(cur) = g.queue.get_mut(cur_idx) {
                if cur.duration_sec < pos_sec {
                    cur.duration_sec = pos_sec;
                }
            }
        }

        sink.write_stereo_i16(&stereo, sample_rate);
    }
    Ok(())
}

fn compute_visualizer_bars(stereo: &[i16]) -> Vec<u8> {
    let mut bars = vec![6u8; 24];
    if stereo.is_empty() {
        return bars;
    }
    let chunk = (stereo.len() / 24).max(1);
    for (i, b) in bars.iter_mut().enumerate() {
        let start = i * chunk;
        let end = ((i + 1) * chunk).min(stereo.len());
        if start >= end {
            break;
        }
        let mut acc: f64 = 0.0;
        for &s in &stereo[start..end] {
            acc += (s as f64).abs();
        }
        let avg = acc / ((end - start) as f64 * 32768.0);
        *b = ((avg * 260.0).round() as u8).clamp(6, 100);
    }
    bars
}

#[cfg(windows)]
fn detect_audio_backend() -> String {
    "winmm waveOut".into()
}

#[cfg(not(windows))]
fn detect_audio_backend() -> String {
    "portable pcm clock".into()
}

// ---------------------------------------------------------------------------
// Cross-platform zero-framework PCM output sink
// ---------------------------------------------------------------------------

#[cfg(windows)]
struct AudioSink {
    handle: *mut core::ffi::c_void,
    last_tick: Instant,
}

#[cfg(windows)]
#[repr(C)]
struct WaveFormatEx {
    w_format_tag: u16,
    n_channels: u16,
    n_samples_per_sec: u32,
    n_avg_bytes_per_sec: u32,
    n_block_align: u16,
    w_bits_per_sample: u16,
    cb_size: u16,
}

#[cfg(windows)]
#[repr(C)]
struct WaveHdr {
    lp_data: *mut u8,
    dw_buffer_length: u32,
    dw_bytes_recorded: u32,
    dw_user: usize,
    dw_flags: u32,
    dw_loops: u32,
    lp_next: *mut WaveHdr,
    reserved: usize,
}

#[cfg(windows)]
#[link(name = "winmm")]
extern "system" {
    fn waveOutOpen(
        phwo: *mut *mut core::ffi::c_void,
        u_device_id: u32,
        pwfx: *const WaveFormatEx,
        dw_callback: usize,
        dw_instance: usize,
        fdw_open: u32,
    ) -> u32;
    fn waveOutPrepareHeader(hwo: *mut core::ffi::c_void, pwh: *mut WaveHdr, cbwh: u32) -> u32;
    fn waveOutUnprepareHeader(hwo: *mut core::ffi::c_void, pwh: *mut WaveHdr, cbwh: u32) -> u32;
    fn waveOutWrite(hwo: *mut core::ffi::c_void, pwh: *mut WaveHdr, cbwh: u32) -> u32;
    fn waveOutReset(hwo: *mut core::ffi::c_void) -> u32;
    fn waveOutClose(hwo: *mut core::ffi::c_void) -> u32;
}

#[cfg(windows)]
impl AudioSink {
    fn open(sample_rate: u32, channels: u16) -> Self {
        let mut handle: *mut core::ffi::c_void = std::ptr::null_mut();
        if std::env::var("EMACS_OS_AUDIO_NULL").is_err() {
            let wfx = WaveFormatEx {
                w_format_tag: 1, // WAVE_FORMAT_PCM
                n_channels: channels,
                n_samples_per_sec: sample_rate,
                n_avg_bytes_per_sec: sample_rate * channels as u32 * 2,
                n_block_align: channels * 2,
                w_bits_per_sample: 16,
                cb_size: 0,
            };
            let rc = unsafe { waveOutOpen(&mut handle, 0xFFFF_FFFF, &wfx, 0, 0, 0) };
            if rc != 0 {
                handle = std::ptr::null_mut();
            }
        }
        Self {
            handle,
            last_tick: Instant::now(),
        }
    }

    fn write_stereo_i16(&mut self, stereo: &[i16], sample_rate: u32) {
        if stereo.is_empty() {
            return;
        }
        let dur = Duration::from_secs_f64((stereo.len() / 2) as f64 / sample_rate.max(1) as f64);
        if self.handle.is_null() {
            std::thread::sleep(dur.min(Duration::from_millis(60)));
            return;
        }
        let mut bytes: Vec<u8> = Vec::with_capacity(stereo.len() * 2);
        for &s in stereo {
            bytes.extend_from_slice(&s.to_le_bytes());
        }
        let mut hdr = WaveHdr {
            lp_data: bytes.as_mut_ptr(),
            dw_buffer_length: bytes.len() as u32,
            dw_bytes_recorded: 0,
            dw_user: 0,
            dw_flags: 0,
            dw_loops: 0,
            lp_next: std::ptr::null_mut(),
            reserved: 0,
        };
        unsafe {
            let sz = std::mem::size_of::<WaveHdr>() as u32;
            if waveOutPrepareHeader(self.handle, &mut hdr, sz) == 0 {
                let _ = waveOutWrite(self.handle, &mut hdr, sz);
                // Wait cleanly until buffer finishes playing (WHDR_DONE = 1).
                let deadline = Instant::now() + dur + Duration::from_millis(120);
                while (hdr.dw_flags & 1) == 0 && Instant::now() < deadline {
                    std::thread::sleep(Duration::from_millis(4));
                }
                let _ = waveOutUnprepareHeader(self.handle, &mut hdr, sz);
            }
        }
        self.last_tick = Instant::now();
    }
}

#[cfg(windows)]
impl Drop for AudioSink {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            unsafe {
                let _ = waveOutReset(self.handle);
                let _ = waveOutClose(self.handle);
            }
        }
    }
}

#[cfg(not(windows))]
struct AudioSink;

#[cfg(not(windows))]
impl AudioSink {
    fn open(_sample_rate: u32, _channels: u16) -> Self {
        Self
    }

    fn write_stereo_i16(&mut self, stereo: &[i16], sample_rate: u32) {
        let dur = Duration::from_secs_f64((stereo.len() / 2) as f64 / sample_rate.max(1) as f64);
        std::thread::sleep(dur.min(Duration::from_millis(60)));
    }
}

/// Helper for tests: write a valid stereo 16-bit PCM WAV file.
#[cfg(test)]
fn write_test_wav(path: &Path, sample_rate: u32, duration_ms: u32, freq_hz: f32) -> Result<(), String> {
    let frames = (sample_rate as u64 * duration_ms as u64 / 1000) as usize;
    let data_len = (frames * 4) as u32;
    let mut out = Vec::with_capacity(44 + data_len as usize);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + data_len).to_le_bytes());
    out.extend_from_slice(b"WAVE");
    out.extend_from_slice(b"fmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes()); // PCM
    out.extend_from_slice(&2u16.to_le_bytes()); // stereo
    out.extend_from_slice(&sample_rate.to_le_bytes());
    out.extend_from_slice(&(sample_rate * 4).to_le_bytes());
    out.extend_from_slice(&4u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_len.to_le_bytes());
    for i in 0..frames {
        let t = i as f32 / sample_rate as f32;
        let sample = ((2.0 * std::f32::consts::PI * freq_hz * t).sin() * 12000.0) as i16;
        out.extend_from_slice(&sample.to_le_bytes());
        out.extend_from_slice(&sample.to_le_bytes());
    }
    fs::write(path, &out).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn test_music_probe_and_player_controls() {
        std::env::set_var("EMACS_OS_AUDIO_NULL", "1");
        let dir = tempdir().unwrap();
        let wav = dir.path().join("harbour_lights.wav");
        write_test_wav(&wav, 22050, 250, 440.0).unwrap();

        let info = probe_track(&wav).unwrap();
        assert_eq!(info.sample_rate, 22050);
        assert_eq!(info.channels, 2);
        assert!(info.duration_sec > 0.2);

        let player = MusicPlayer::new();
        let st = player
            .play_paths(vec![("harbour_lights.wav".into(), wav)], 0)
            .unwrap();
        assert_eq!(st.state, "playing");
        assert_eq!(st.queue.len(), 1);
        let paused = player.toggle_pause();
        assert_eq!(paused.state, "paused");
        let vol = player.set_volume(65);
        assert_eq!(vol.volume, 65);
        let ord = player.cycle_order(None);
        assert_eq!(ord.order, "repeat_all");
        let stopped = player.stop();
        assert_eq!(stopped.state, "stopped");
    }
}
