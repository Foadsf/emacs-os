//! Console handling and the first-start window on Windows.
//!
//! The launcher is a console program so that `emacs-os --tui`, `--selftest`
//! and `--print-version` work from any shell.  Started from Explorer it must
//! not show a console: the manifest says so to Windows 11 24H2 and later, and
//! `detach_own_console` does it on older systems.

use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicU32, Ordering};
use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows_sys::Win32::Graphics::Gdi::{
    BeginPaint, CreateFontW, CreateSolidBrush, DeleteObject, DrawTextW, EndPaint, FillRect,
    InvalidateRect, SelectObject, SetBkMode, SetTextColor, CLEARTYPE_QUALITY, DT_LEFT,
    DT_NOPREFIX, DT_SINGLELINE, PAINTSTRUCT, TRANSPARENT,
};
use windows_sys::Win32::System::Console::{
    AllocConsole, FreeConsole, GetConsoleMode, GetConsoleProcessList, GetConsoleWindow, GetStdHandle,
    SetConsoleCtrlHandler, SetStdHandle, STD_ERROR_HANDLE, STD_INPUT_HANDLE, STD_OUTPUT_HANDLE,
};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::UI::HiDpi::GetDpiForSystem;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, GetClientRect, GetMessageW,
    GetSystemMetrics, LoadCursorW, LoadIconW, MessageBoxW, PostQuitMessage, RegisterClassW,
    SetTimer, ShowWindow, TranslateMessage, IDC_ARROW, MB_ICONERROR, MB_OK, MSG, SM_CXSCREEN,
    SM_CYSCREEN, SW_SHOWNORMAL, WM_CLOSE, WM_DESTROY, WM_PAINT, WM_TIMER, WNDCLASSW, WS_CAPTION,
    WS_POPUP, WS_VISIBLE,
};

/// Do not open a console for a child that has windows of its own.
pub const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// Unpacking progress in tenths of a percent; `DONE` closes the window.
static PROGRESS: AtomicU32 = AtomicU32::new(0);
const DONE: u32 = u32::MAX;

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(Some(0)).collect()
}

/// Let go of a console that Windows opened for this process alone.  Its standard handles
/// go with it: Windows before 11 24H2 refuses to start a child that would inherit them.
pub fn detach_own_console() {
    let mut pids = [0u32; 2];
    unsafe {
        if GetConsoleProcessList(pids.as_mut_ptr(), 2) == 1 {
            for id in [STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE] {
                if GetConsoleMode(GetStdHandle(id), &mut 0) != 0 {
                    SetStdHandle(id, null_mut());
                }
            }
            FreeConsole();
        }
    }
}

/// Make sure there is a console for the text interface, and keep Ctrl+C,
/// which Emacs reads as a key, from ending the launcher.
pub fn prepare_console() {
    unsafe extern "system" fn ignore(_event: u32) -> i32 {
        1
    }
    unsafe {
        if GetConsoleWindow().is_null() && GetConsoleProcessList([0u32; 1].as_mut_ptr(), 1) == 0 {
            AllocConsole();
        }
        SetConsoleCtrlHandler(Some(ignore), 1);
    }
}

pub fn has_console() -> bool {
    unsafe { GetConsoleProcessList([0u32; 1].as_mut_ptr(), 1) != 0 }
}

pub fn error_box(text: &str) {
    unsafe {
        MessageBoxW(null_mut(), wide(text).as_ptr(), wide("Emacs OS").as_ptr(), MB_OK | MB_ICONERROR);
    }
}

pub fn set_progress(done: u64, total: u64) {
    PROGRESS.store((done * 1000 / total.max(1)).min(1000) as u32, Ordering::Relaxed);
}

/// Show the first-start window until the returned guard is dropped.
pub fn show_progress() -> ProgressWindow {
    PROGRESS.store(0, Ordering::Relaxed);
    ProgressWindow(Some(std::thread::spawn(run_window)))
}

pub struct ProgressWindow(Option<std::thread::JoinHandle<()>>);

impl Drop for ProgressWindow {
    fn drop(&mut self) {
        PROGRESS.store(DONE, Ordering::Relaxed);
        if let Some(t) = self.0.take() {
            let _ = t.join();
        }
    }
}

fn scaled(px: i32) -> i32 {
    px * unsafe { GetDpiForSystem() } as i32 / 96
}

fn run_window() {
    unsafe {
        let instance = GetModuleHandleW(null());
        let class = wide("EmacsOSFirstStart");
        let wc = WNDCLASSW {
            style: 0,
            lpfnWndProc: Some(window_proc),
            cbClsExtra: 0,
            cbWndExtra: 0,
            hInstance: instance,
            hIcon: LoadIconW(instance, 1 as *const u16),
            hCursor: LoadCursorW(null_mut(), IDC_ARROW),
            hbrBackground: null_mut(),
            lpszMenuName: null(),
            lpszClassName: class.as_ptr(),
        };
        RegisterClassW(&wc);
        let (w, h) = (scaled(420), scaled(170));
        let hwnd = CreateWindowExW(
            0,
            class.as_ptr(),
            wide("Emacs OS").as_ptr(),
            WS_POPUP | WS_CAPTION | WS_VISIBLE,
            (GetSystemMetrics(SM_CXSCREEN) - w) / 2,
            (GetSystemMetrics(SM_CYSCREEN) - h) / 2,
            w,
            h,
            null_mut(),
            null_mut(),
            instance,
            null(),
        );
        if hwnd.is_null() {
            return;
        }
        ShowWindow(hwnd, SW_SHOWNORMAL);
        SetTimer(hwnd, 1, 50, None);
        let mut msg: MSG = std::mem::zeroed();
        while GetMessageW(&mut msg, null_mut(), 0, 0) > 0 {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
}

unsafe extern "system" fn window_proc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        WM_TIMER => {
            if PROGRESS.load(Ordering::Relaxed) == DONE {
                DestroyWindow(hwnd);
            } else {
                InvalidateRect(hwnd, null(), 0);
            }
            0
        }
        // Closing the window would leave a half-unpacked application behind.
        WM_CLOSE => 0,
        WM_DESTROY => {
            PostQuitMessage(0);
            0
        }
        WM_PAINT => {
            paint(hwnd);
            0
        }
        _ => DefWindowProcW(hwnd, msg, wp, lp),
    }
}

unsafe fn paint(hwnd: HWND) {
    let mut ps: PAINTSTRUCT = std::mem::zeroed();
    let dc = BeginPaint(hwnd, &mut ps);
    let mut area: RECT = std::mem::zeroed();
    GetClientRect(hwnd, &mut area);
    let fill = |rect: &RECT, color: u32| {
        let brush = CreateSolidBrush(color);
        FillRect(dc, rect, brush);
        DeleteObject(brush);
    };
    // COLORREF is 0x00BBGGRR.
    fill(&area, 0x0017_110D);

    let text = |s: &str, top: i32, size: i32, weight: i32, color: u32| {
        let font = CreateFontW(
            -scaled(size), 0, 0, 0, weight, 0, 0, 0, 1, 0, 0, CLEARTYPE_QUALITY as u32, 0,
            wide("Segoe UI").as_ptr(),
        );
        let old = SelectObject(dc, font);
        SetBkMode(dc, TRANSPARENT as i32);
        SetTextColor(dc, color);
        let mut r = RECT {
            left: scaled(24),
            top: scaled(top),
            right: area.right - scaled(24),
            bottom: scaled(top + size * 2),
        };
        DrawTextW(dc, wide(s).as_ptr(), -1, &mut r, DT_LEFT | DT_SINGLELINE | DT_NOPREFIX);
        SelectObject(dc, old);
        DeleteObject(font);
    };
    text("Getting Emacs OS ready", 20, 18, 600, 0x00F3_EDE6);
    text("This happens once, the first time a version starts.", 52, 13, 400, 0x009E_948B);

    let value = PROGRESS.load(Ordering::Relaxed).min(1000) as i32;
    let track = RECT {
        left: scaled(24),
        top: scaled(92),
        right: area.right - scaled(24),
        bottom: scaled(98),
    };
    fill(&track, 0x003D_3630);
    let bar = RECT {
        right: track.left + (track.right - track.left) * value / 1000,
        ..track
    };
    fill(&bar, 0x00FF_A658);
    EndPaint(hwnd, &ps);
}