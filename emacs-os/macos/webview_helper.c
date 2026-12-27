/*
 * SDK-free native macOS AppKit + WKWebView helper for Emacs OS.
 *
 * Links ONLY against /usr/lib/libSystem.B.dylib via `zig cc -target aarch64-macos`
 * or `x86_64-macos` on Linux/Windows CI runners (no Xcode, no Apple SDK).
 * At runtime, dlopen()s libobjc, Foundation, AppKit, and WebKit from the macOS
 * dyld shared cache and opens a native NSWindow hosting a WKWebView.
 *
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#include <dlfcn.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>

typedef void *id;
typedef void *SEL;
typedef void *Class;
typedef double CGFloat;
typedef long NSInteger;
typedef unsigned long NSUInteger;
#if defined(__aarch64__)
typedef _Bool BOOL;
#else
typedef signed char BOOL;
#endif
#define YES ((BOOL)1)
#define NO ((BOOL)0)
#define nil ((id)0)

typedef struct { CGFloat x, y; } NSPoint;
typedef struct { CGFloat width, height; } NSSize;
typedef struct { NSPoint origin; NSSize size; } NSRect;

static void *fn_msgSend;
static Class (*fn_getClass)(const char *);
static SEL (*fn_sel)(const char *);

#define S(name) fn_sel(name)
#define C(name) ((id)fn_getClass(name))
#define MSG(ret, ...) ((ret (*)(__VA_ARGS__))fn_msgSend)

static id nsstr(const char *utf8) {
    return MSG(id, id, SEL, const char *)(C("NSString"), S("stringWithUTF8String:"), utf8);
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "Usage: emacs-os-webview <https-url> [profile-dir] [x,y,w,h] [title]\n");
        return 2;
    }
    const char *url_str = argv[1];
    double rx = 120.0, ry = 120.0, rw = 1180.0, rh = 780.0;
    if (argc >= 4 && argv[3][0] != '\0') {
        sscanf(argv[3], "%lf,%lf,%lf,%lf", &rx, &ry, &rw, &rh);
        if (rw < 320.0) rw = 520.0;
        if (rh < 320.0) rh = 640.0;
    }
    const char *win_title = (argc >= 5 && argv[4][0] != '\0') ? argv[4] : "Emacs OS WebView";

    void *libobjc = dlopen("/usr/lib/libobjc.A.dylib", RTLD_LAZY | RTLD_GLOBAL);
    void *appkit = dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", RTLD_LAZY | RTLD_GLOBAL);
    void *webkit = dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_LAZY | RTLD_GLOBAL);
    if (!libobjc || !appkit || !webkit) {
        fprintf(stderr, "Failed to load macOS system frameworks via dlopen.\n");
        return 1;
    }

    fn_msgSend = dlsym(libobjc, "objc_msgSend");
    fn_getClass = (Class (*)(const char *))dlsym(libobjc, "objc_getClass");
    fn_sel = (SEL (*)(const char *))dlsym(libobjc, "sel_registerName");

    id pool = MSG(id, id, SEL)(MSG(id, id, SEL)(C("NSAutoreleasePool"), S("alloc")), S("init"));
    id app = MSG(id, id, SEL)(C("NSApplication"), S("sharedApplication"));
    MSG(BOOL, id, SEL, NSInteger)(app, S("setActivationPolicy:"), 0); /* NSApplicationActivationPolicyRegular */

    NSRect frame = {{rx, ry}, {rw, rh}};
    NSUInteger style = (1u << 0) | (1u << 1) | (1u << 2) | (1u << 3); /* titled|closable|miniaturizable|resizable */
    id win = MSG(id, id, SEL, NSRect, NSUInteger, NSUInteger, BOOL)(
        MSG(id, id, SEL)(C("NSWindow"), S("alloc")),
        S("initWithContentRect:styleMask:backing:defer:"),
        frame, style, 2, NO);
    MSG(void, id, SEL, id)(win, S("setTitle:"), nsstr(win_title));

    id cfg = MSG(id, id, SEL)(MSG(id, id, SEL)(C("WKWebViewConfiguration"), S("alloc")), S("init"));
    /* Use non-persistent ephemeral data store for clean enclave isolation */
    id ephemeral = MSG(id, id, SEL)(C("WKWebsiteDataStore"), S("nonPersistentDataStore"));
    MSG(void, id, SEL, id)(cfg, S("setWebsiteDataStore:"), ephemeral);

    NSRect bounds = {{0.0, 0.0}, {1180.0, 780.0}};
    id webview = MSG(id, id, SEL, NSRect, id)(
        MSG(id, id, SEL)(C("WKWebView"), S("alloc")),
        S("initWithFrame:configuration:"), bounds, cfg);

    id nsurl = MSG(id, id, SEL, id)(C("NSURL"), S("URLWithString:"), nsstr(url_str));
    id req = MSG(id, id, SEL, id)(C("NSURLRequest"), S("requestWithURL:"), nsurl);
    MSG(id, id, SEL, id)(webview, S("loadRequest:"), req);

    MSG(void, id, SEL, id)(win, S("setContentView:"), webview);
    MSG(void, id, SEL, id)(win, S("makeKeyAndOrderFront:"), nil);
    MSG(void, id, SEL, BOOL)(app, S("activateIgnoringOtherApps:"), YES);
    MSG(void, id, SEL)(app, S("run"));
    MSG(void, id, SEL)(pool, S("drain"));
    return 0;
}
