//! A console for the terminal of Emacs OS on Windows.
//!
//! `emacs-os-daemon --console COLUMNS ROWS PROGRAM [ARGUMENT...]` runs PROGRAM in a console without a
//! window (a pseudoconsole) and connects it to its own input and output, which are pipes to Emacs.
//! Emacs draws the output with `term.el`, which knows only part of what programs send today, so
//! `Translator` puts the rest into words that it knows.  `ESC [ 8 ; ROWS ; COLUMNS t` in the input
//! changes the size.
//!
//! The end of the program, of the input, or of this process ends everything in the console.

/// The largest number that is taken from a control sequence.
const MOST: u32 = 9999;

/// Reads the size changes out of what Emacs sends.
#[derive(Default)]
pub struct Input {
    held: Vec<u8>,
}

impl Input {
    /// Return the keys in BYTES, and the last new size (columns, rows).
    pub fn feed(&mut self, bytes: &[u8]) -> (Vec<u8>, Option<(i16, i16)>) {
        let mut all = std::mem::take(&mut self.held);
        all.extend_from_slice(bytes);
        let (mut keys, mut size, mut i) = (Vec::with_capacity(all.len()), None, 0);
        while i < all.len() {
            let rest = &all[i..];
            if rest.starts_with(b"\x1b[8;") {
                let digits = rest[4..].iter().take_while(|b| b.is_ascii_digit() || **b == b';').count();
                match rest.get(4 + digits) {
                    Some(b't') => {
                        let text = String::from_utf8_lossy(&rest[4..4 + digits]).into_owned();
                        let mut n = text.split(';').map(|n| n.parse::<i16>().unwrap_or(0));
                        if let (Some(rows @ 1..), Some(columns @ 1..)) = (n.next(), n.next()) {
                            size = Some((columns, rows));
                        }
                        i += 4 + digits + 1;
                        continue;
                    }
                    None if digits < 12 => {
                        self.held = rest.to_vec();
                        break;
                    }
                    _ => {}
                }
            }
            keys.push(all[i]);
            i += 1;
        }
        (keys, size)
    }
}

#[derive(Default, PartialEq)]
enum State {
    #[default]
    Text,
    Escape,
    /// `ESC ( 0` and the like: the byte says which character set is chosen.
    Charset(u8),
    /// Between `ESC [` and the last byte.
    Control,
    /// A title, a link, a picture: everything up to BEL or `ESC \`.
    Ignore,
    IgnoreEscape,
}

/// Turns what programs send to an xterm into what `term.el` understands.
#[derive(Default)]
pub struct Translator {
    state: State,
    control: Vec<u8>,
    /// The last character, for the sequence that repeats it.
    last: Vec<u8>,
    /// Whether the character sets G0 and G1 are line drawing, and which of them is in use.
    lines: [bool; 2],
    shifted: usize,
    /// Answers to questions of programs, to be sent to the console.
    pub replies: Vec<u8>,
}

impl Translator {
    pub fn feed(&mut self, bytes: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(bytes.len() + bytes.len() / 4);
        for &b in bytes {
            match self.state {
                State::Text => self.text(b, &mut out),
                State::Escape => self.escape(b, &mut out),
                State::Charset(which) => {
                    if let b'(' | b')' = which {
                        self.lines[(which - b'(') as usize] = b == b'0';
                    }
                    self.state = State::Text;
                }
                State::Control => match b {
                    0x40..=0x7e => {
                        self.state = State::Text;
                        let control = std::mem::take(&mut self.control);
                        self.control(&control, b, &mut out);
                    }
                    0x1b => self.begin_escape(),
                    0x18 | 0x1a => self.state = State::Text,
                    // Control characters work in the middle of a sequence, too.
                    0..=0x1f => self.text(b, &mut out),
                    _ if self.control.len() < 256 => self.control.push(b),
                    _ => {}
                },
                State::Ignore => match b {
                    0x07 | 0x18 | 0x1a => self.state = State::Text,
                    0x1b => self.state = State::IgnoreEscape,
                    _ => {}
                },
                State::IgnoreEscape => {
                    self.begin_escape();
                    if b != b'\\' {
                        self.escape(b, &mut out);
                    } else {
                        self.state = State::Text;
                    }
                }
            }
        }
        out
    }

    fn begin_escape(&mut self) {
        self.control.clear();
        self.state = State::Escape;
    }

    fn text(&mut self, b: u8, out: &mut Vec<u8>) {
        match b {
            0x1b => self.begin_escape(),
            0x0b | 0x0c => out.push(b'\n'),
            0x0e => self.shifted = 1,
            0x0f => self.shifted = 0,
            0x07..=0x0a | 0x0d => out.push(b),
            0..=0x1f | 0x7f => {}
            0x5f..=0x7e if self.lines[self.shifted] => {
                const LINES: [char; 32] = [
                    ' ', '◆', '▒', '␉', '␌', '␍', '␊', '°', '±', '␤', '␋', '┘', '┐', '┌', '└', '┼', '⎺', '⎻', '─', '⎼', '⎽',
                    '├', '┤', '┴', '┬', '│', '≤', '≥', 'π', '≠', '£', '·',
                ];
                self.last = LINES[(b - 0x5f) as usize].to_string().into_bytes();
                out.extend_from_slice(&self.last);
            }
            _ => {
                if b & 0xc0 != 0x80 {
                    self.last.clear();
                }
                if self.last.len() < 4 {
                    self.last.push(b);
                }
                out.push(b);
            }
        }
    }

    fn escape(&mut self, b: u8, out: &mut Vec<u8>) {
        self.state = State::Text;
        match b {
            b'[' => self.state = State::Control,
            b']' | b'P' | b'X' | b'^' | b'_' => self.state = State::Ignore,
            0x20..=0x2f => self.state = State::Charset(b),
            0x1b => self.state = State::Escape,
            b'E' => out.extend_from_slice(b"\r\x1bD"),
            b'7' | b'8' | b'D' | b'M' => out.extend_from_slice(&[0x1b, b]),
            b'c' => {
                (self.lines, self.shifted) = ([false; 2], 0);
                out.extend_from_slice(b"\x1b[47l\x1bc");
            }
            _ => {}
        }
    }

    fn control(&mut self, control: &[u8], last: u8, out: &mut Vec<u8>) {
        let marked = matches!(control.first(), Some(b'<'..=b'?'));
        let digits = if marked { &control[1..] } else { control };
        // Bytes before the last one that are no numbers make it another sequence, which term.el lacks.
        if digits.iter().any(|b| !b.is_ascii_digit() && *b != b';' && *b != b':') {
            return;
        }
        let digits = String::from_utf8_lossy(digits).into_owned();
        let number = |s: &str| s.parse::<u32>().unwrap_or(0).min(MOST);
        let params: Vec<u32> = digits.split(';').map(|p| number(p.split(':').next().unwrap_or(""))).collect();
        let count = params[0].max(1);
        let mut say = |text: String| out.extend_from_slice(text.as_bytes());

        if marked {
            match (control[0], last) {
                (b'?', b'h' | b'l') => {
                    let last = last as char;
                    for p in params {
                        match p {
                            // The other screen.  1049 also keeps the place of the cursor.
                            47 | 1047 => say(format!("\x1b[47{last}")),
                            1049 if last == 'h' => say("\x1b7\x1b[47h".into()),
                            1049 => say("\x1b[47l\x1b8".into()),
                            // Without the mark, which term.el does not see; emacs-os-console.el reads it.
                            25 => say(format!("\x1b[25{last}")),
                            _ => {}
                        }
                    }
                }
                (b'>', b'c') => self.replies.extend_from_slice(b"\x1b[>0;10;1c"),
                _ => {}
            }
            return;
        }
        match last {
            b'm' => {
                let colors = colors(&digits);
                if !colors.is_empty() {
                    say(format!("\x1b[{colors}m"));
                }
            }
            b'f' | b'H' => say(format!("\x1b[{};{}H", count, params.get(1).copied().unwrap_or(1).max(1))),
            b'G' | b'`' if count == 1 => say("\r".into()),
            b'G' | b'`' => say(format!("\r\x1b[{}C", count - 1)),
            b'E' => say(format!("\r\x1b[{count}B")),
            b'F' => say(format!("\r\x1b[{count}A")),
            b'a' => say(format!("\x1b[{count}C")),
            b'e' => say(format!("\x1b[{count}B")),
            b'I' => say("\t".repeat(count.min(100) as usize)),
            b's' if digits.is_empty() => say("\x1b7".into()),
            b'u' if digits.is_empty() => say("\x1b8".into()),
            b'b' => {
                for _ in 0..count.min(1000) {
                    out.extend_from_slice(&self.last);
                }
            }
            b'c' => self.replies.extend_from_slice(b"\x1b[?61;22c"),
            b'n' if params[0] == 5 => self.replies.extend_from_slice(b"\x1b[0n"),
            b'n' if params[0] == 6 => say("\x1b[6n".into()),
            // 3 clears only what has scrolled away; term.el would clear the screen.
            b'J' if params[0] > 2 => {}
            b'h' | b'l' if params != [4] => {}
            b'A'..=b'D' | b'J'..=b'M' | b'P' | b'S' | b'T' | b'X' | b'@' | b'd' | b'h' | b'l' | b'r' => {
                say(format!("\x1b[{}{}", digits, last as char))
            }
            _ => {}
        }
    }
}

/// Return the parameters of `ESC [ ... m` that term.el has; the others would reset all colors there.
fn colors(params: &str) -> String {
    let mut out: Vec<String> = Vec::new();
    // Colons group what belongs together, as in 38:2::R:G:B; with semicolons it has to be counted.
    let mut groups = params.split(';').peekable();
    while let Some(group) = groups.next() {
        let parts: Vec<&str> = group.split(':').collect();
        let code: u32 = parts[0].parse().unwrap_or(0);
        match code {
            38 | 48 | 58 => {
                let mut color: Vec<u32> = parts[1..].iter().map(|p| p.parse().unwrap_or(0)).collect();
                if parts.len() == 1 {
                    let kind = groups.next().and_then(|k| k.parse().ok()).unwrap_or(0);
                    color.push(kind);
                    for _ in 0..if kind == 2 { 3 } else { usize::from(kind == 5) } {
                        color.push(groups.next().and_then(|n| n.parse().ok()).unwrap_or(0));
                    }
                }
                let n = color.len();
                match color.first() {
                    Some(5) if code != 58 && n > 1 => out.push(format!("{code};5;{}", color[1].min(255))),
                    Some(2) if code != 58 && n > 3 => {
                        let rgb: Vec<String> = color[n.min(6) - 3..n.min(6)].iter().map(|c| c.min(&255).to_string()).collect();
                        out.push(format!("{code};2;{}", rgb.join(";")));
                    }
                    _ => {}
                }
            }
            4 if parts.get(1) == Some(&"0") => out.push("24".into()),
            21 => out.push("4".into()),
            0..=5 | 7 | 8 | 22..=25 | 27 | 30..=37 | 39..=47 | 49 | 90..=97 | 100..=107 => out.push(code.to_string()),
            // Shown again after ESC [ 8 m: term.el can only do that by a reset, so leave it to the program.
            _ => {}
        }
    }
    out.join(";")
}

/// Return ARGUMENTS as one line that programs take apart into the same arguments.
#[cfg(any(windows, test))]
fn command_line(arguments: &[String]) -> String {
    let mut line = String::new();
    for a in arguments {
        if !line.is_empty() {
            line.push(' ');
        }
        if !a.is_empty() && !a.contains([' ', '\t', '"']) {
            line.push_str(a);
            continue;
        }
        line.push('"');
        let mut slashes = 0;
        for c in a.chars() {
            if c == '"' {
                line.push_str(&"\\".repeat(slashes + 1));
            }
            slashes = if c == '\\' { slashes + 1 } else { 0 };
            line.push(c);
        }
        line.push_str(&"\\".repeat(slashes));
        line.push('"');
    }
    line
}

/// Run what ARGUMENTS (COLUMNS ROWS PROGRAM...) say, and return its exit code.
#[cfg(windows)]
pub fn run(arguments: &[String]) -> Result<i32, String> {
    use std::io::{Read, Write};
    use std::mem::{size_of, transmute, zeroed};
    use std::os::windows::io::{AsRawHandle, FromRawHandle};
    use std::ptr::{null, null_mut};
    use std::sync::mpsc;
    use std::time::Duration;
    use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
    use windows_sys::Win32::System::Console::{SetConsoleCtrlHandler, COORD};
    use windows_sys::Win32::System::LibraryLoader::{GetModuleHandleW, GetProcAddress};
    use windows_sys::Win32::System::Pipes::CreatePipe;
    use windows_sys::Win32::System::Threading::{
        CreateProcessW, GetExitCodeProcess, InitializeProcThreadAttributeList, UpdateProcThreadAttribute, WaitForSingleObject,
        EXTENDED_STARTUPINFO_PRESENT, INFINITE, PROCESS_INFORMATION, PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, STARTF_USESTDHANDLES,
        STARTUPINFOEXW,
    };

    // Looked up here: the service itself also runs on systems that do not have them.
    type Create = unsafe extern "system" fn(COORD, HANDLE, HANDLE, u32, *mut isize) -> i32;
    type Resize = unsafe extern "system" fn(isize, COORD) -> i32;
    type Close = unsafe extern "system" fn(isize);
    let wide = |s: &str| s.encode_utf16().chain(Some(0)).collect::<Vec<u16>>();
    let kernel = wide("kernel32.dll");
    let find = |name: &'static [u8]| unsafe {
        GetProcAddress(GetModuleHandleW(kernel.as_ptr()), name.as_ptr())
            .ok_or_else(|| "The terminal needs Windows 10 version 1809 or later.".to_string())
    };
    let create: Create = unsafe { transmute(find(b"CreatePseudoConsole\0")?) };
    let resize: Resize = unsafe { transmute(find(b"ResizePseudoConsole\0")?) };
    let close: Close = unsafe { transmute(find(b"ClosePseudoConsole\0")?) };
    let failed = |what: &str| format!("{what}: {}", std::io::Error::last_os_error());

    let number = |i: usize| arguments.get(i).and_then(|n| n.parse::<i16>().ok()).filter(|n| *n > 0);
    let (Some(columns), Some(rows), true) = (number(0), number(1), arguments.len() > 2) else {
        return Err("usage: --console COLUMNS ROWS PROGRAM [ARGUMENT...]".into());
    };

    // Nobody inherits the pipes, neither these nor the ones of Emacs (`keep_pipes_private`): Emacs
    // waits for the last copy of its own to close, and would freeze if a program kept one.
    let pipe = || unsafe {
        let (mut read, mut write): (HANDLE, HANDLE) = (null_mut(), null_mut());
        if CreatePipe(&mut read, &mut write, null(), 0) == 0 {
            return Err(failed("No pipe"));
        }
        Ok((std::fs::File::from_raw_handle(read as _), std::fs::File::from_raw_handle(write as _)))
    };
    let (input, mut keys) = pipe()?;
    let (mut screen, output) = pipe()?;
    let mut console = 0isize;
    let result = unsafe { create(COORD { X: columns, Y: rows }, input.as_raw_handle() as _, output.as_raw_handle() as _, 0, &mut console) };
    if result < 0 {
        return Err(format!("No console: {}", std::io::Error::from_raw_os_error(result)));
    }
    drop((input, output));

    let process = unsafe {
        // Emacs starts this process so that it ignores Ctrl+C, and the programs would inherit that.
        SetConsoleCtrlHandler(None, 0);
        let mut size = 0usize;
        InitializeProcThreadAttributeList(null_mut(), 1, 0, &mut size);
        let mut attributes = vec![0usize; size.div_ceil(size_of::<usize>())];
        let mut start: STARTUPINFOEXW = zeroed();
        start.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
        // No handles, or Windows gives the program copies of the pipes of this process after all.
        start.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        start.lpAttributeList = attributes.as_mut_ptr() as _;
        if InitializeProcThreadAttributeList(start.lpAttributeList, 1, 0, &mut size) == 0
            || UpdateProcThreadAttribute(
                start.lpAttributeList,
                0,
                PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE as usize,
                console as *const _,
                size_of::<isize>(),
                null_mut(),
                null(),
            ) == 0
        {
            return Err(failed("No console"));
        }
        let mut made: PROCESS_INFORMATION = zeroed();
        let mut line = wide(&command_line(&arguments[2..]));
        if CreateProcessW(null(), line.as_mut_ptr(), null(), null(), 0, EXTENDED_STARTUPINFO_PRESENT, null(), null(), &start.StartupInfo, &mut made) == 0 {
            return Err(failed(&arguments[2]));
        }
        CloseHandle(made.hThread);
        made.hProcess as usize
    };

    let (ended, end) = mpsc::channel();
    let mut answers = keys.try_clone().map_err(|e| e.to_string())?;
    let drawer = std::thread::spawn(move || {
        let (mut translator, mut buffer) = (Translator::default(), vec![0u8; 65536]);
        let mut emacs = std::io::stdout();
        while let Ok(n @ 1..) = screen.read(&mut buffer) {
            let text = translator.feed(&buffer[..n]);
            if !translator.replies.is_empty() {
                let _ = answers.write_all(&std::mem::take(&mut translator.replies));
            }
            // Go on reading without Emacs: the console waits for it before it closes.
            let _ = emacs.write_all(&text).and_then(|_| emacs.flush());
        }
    });
    let input_ended = ended.clone();
    std::thread::spawn(move || {
        let (mut input, mut buffer) = (Input::default(), vec![0u8; 65536]);
        let mut emacs = std::io::stdin();
        while let Ok(n @ 1..) = emacs.read(&mut buffer) {
            let (text, size) = input.feed(&buffer[..n]);
            if let Some((columns, rows)) = size {
                unsafe { resize(console, COORD { X: columns, Y: rows }) };
            }
            if !text.is_empty() && keys.write_all(&text).is_err() {
                break;
            }
        }
        let _ = input_ended.send(());
    });
    std::thread::spawn(move || {
        unsafe { WaitForSingleObject(process as HANDLE, INFINITE) };
        let _ = ended.send(());
    });
    let _ = end.recv();

    let mut code = 0u32;
    unsafe { GetExitCodeProcess(process as HANDLE, &mut code) };
    // This ends what still runs in the console, which may take its time or never answer.
    let (closed, wait) = mpsc::channel();
    std::thread::spawn(move || {
        unsafe { close(console) };
        let _ = drawer.join();
        let _ = closed.send(());
    });
    let _ = wait.recv_timeout(Duration::from_secs(5));
    Ok(code as i32)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn translate(text: &str) -> String {
        String::from_utf8(Translator::default().feed(text.as_bytes())).unwrap()
    }

    #[test]
    fn text_and_known_sequences_pass() {
        for same in ["Grüße 日本語 😀\r\n", "\x1b[1;31mred\x1b[0m", "\x1b[2J\x1b[K\x1b[3P\x1b[2;5r", "\x1b7\x1b8\x1bM", "\x1b[6n"] {
            assert_eq!(translate(same), same);
        }
    }

    #[test]
    fn what_term_would_print_or_misread_is_left_out() {
        assert_eq!(translate("a\x1b]0;title\x07b\x1b]8;;https://example.org\x1b\\c"), "abc");
        assert_eq!(translate("a\x1bP+q544e\x1b\\b\x1b=c\x1b>d\x1b(Be"), "abcde");
        // term.el would take these for "faint", "clear the screen" and "reset all colors".
        assert_eq!(translate("\x1b[>4;2m\x1b[3J\x1b[58;2;1;2;3m\x1b[9m\x1b[?2004h\x1b[2 q\x1b[8;30;120t"), "");
    }

    #[test]
    fn others_are_translated() {
        assert_eq!(translate("\x1b[?1049hx\x1b[?1049l"), "\x1b7\x1b[47hx\x1b[47l\x1b8");
        assert_eq!(translate("\x1b[?25l\x1b[?12;25h"), "\x1b[25l\x1b[25h");
        assert_eq!(translate("\x1b[H\x1b[5;7f\x1b[1G\x1b[8G"), "\x1b[1;1H\x1b[5;7H\r\r\x1b[7C");
        assert_eq!(translate("é\x1b[3b"), "éééé");
        assert_eq!(translate("\x1b(0lqk\x1b(Blqk"), "┌─┐lqk");
    }

    #[test]
    fn colors_are_normalized() {
        assert_eq!(translate("\x1b[m"), "\x1b[0m");
        assert_eq!(translate("\x1b[38;2;1;2;3;1m"), "\x1b[38;2;1;2;3;1m");
        assert_eq!(translate("\x1b[38:2::1:2:3m\x1b[48:5:200m"), "\x1b[38;2;1;2;3m\x1b[48;5;200m");
        assert_eq!(translate("\x1b[4:3;58;5;9;7m\x1b[4:0m"), "\x1b[4;7m\x1b[24m");
    }

    #[test]
    fn pieces_give_the_same_as_the_whole() {
        let text = "x\x1b]0;t\x1b\\é\x1b[?1049h\x1b[38;5;9m\x1b(0q\x1b(B\x1b[2b\x1b[7d";
        let mut translator = Translator::default();
        let pieces: Vec<u8> = text.as_bytes().iter().flat_map(|b| translator.feed(&[*b])).collect();
        assert_eq!(String::from_utf8(pieces).unwrap(), translate(text));
    }

    #[test]
    fn questions_are_answered() {
        let mut translator = Translator::default();
        assert!(translator.feed(b"\x1b[c\x1b[5n").is_empty());
        assert_eq!(translator.replies, b"\x1b[?61;22c\x1b[0n");
    }

    #[test]
    fn sizes_are_taken_out_of_the_input() {
        let mut input = Input::default();
        assert_eq!(input.feed("é\x1b[8;30;100tb".as_bytes()), ("éb".as_bytes().to_vec(), Some((100, 30))));
        assert_eq!(input.feed(b"\x1b[8;4"), (vec![], None));
        assert_eq!(input.feed(b"0;90t\x1b"), (b"\x1b".to_vec(), Some((90, 40))));
        assert_eq!(input.feed(b"\x1b[8~"), (b"\x1b[8~".to_vec(), None));
    }

    #[test]
    fn arguments_are_quoted() {
        let line = command_line(&["C:\\Program Files\\x.exe".into(), "-a".into(), "say \"hi\"".into(), "c:\\d e\\".into(), "".into()]);
        assert_eq!(line, r#""C:\Program Files\x.exe" -a "say \"hi\"" "c:\d e\\" """#);
    }
}
