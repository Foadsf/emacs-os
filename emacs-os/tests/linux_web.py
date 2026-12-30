#!/usr/bin/env python3
"""Open web pages with the bundled engine on systems that have none: linux_web.py EXE|RUNTIME OUT_DIR [IMAGE...]

Needs docker, sudo, openssl, xdotool, ImageMagick and an X server without access control (xvfb-run -s "-ac ...").
"""
from __future__ import annotations

import http.server
import os
import pathlib
import re
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from collections.abc import Callable

PAGE = b"""<!doctype html><meta charset=utf-8><title>loading</title>
<body style="font:20px sans-serif;background:#fff"><h1>Web page</h1><p>Text, \xc3\xa4\xc3\xb6\xc3\xbc, \xe2\x82\xac</p>
<canvas id=c width=200 height=60></canvas><script>
(async () => {
  const c = document.getElementById("c").getContext("2d"); c.fillStyle = "#e80"; c.fillRect(0, 0, 200, 60);
  const drawn = c.getImageData(5, 5, 1, 1).data[0];
  const visits = +(document.cookie.match(/visits=(\\d+)/) || [0, 0])[1] + 1;
  document.cookie = "visits=" + visits;
  localStorage.x = "kept";
  const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode("x"));
  const echo = await (await fetch("/echo", {method: "POST", body: "sent"})).text();
  document.title = `drawn=${drawn} visits=${visits} stored=${localStorage.x} hash=${hash.byteLength} echo=${echo}`;
})().catch(e => document.title = "failed " + e);
</script>"""

FORM = b"""<!doctype html><meta charset=utf-8><title>loading</title><body style="background:#fff">
<input id=i style="position:fixed;left:50px;top:50px;width:600px;height:60px;font-size:30px"><script>
i.oninput = () => document.title = "typed=" + encodeURI(i.value);
i.onfocus = () => document.title = "focus";
document.title = "form ready";</script>"""

IMAGES = ("ubuntu:22.04", "debian:12", "fedora:latest", "almalinux:9", "opensuse/leap:15.6", "archlinux:latest", "alpine:latest")

TYPED = "someone.é@example.org"

PROBE = r"""
#include <arpa/inet.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int main (void)
{
  char p[4096]; struct sockaddr_in a = { AF_INET, htons (atoi (getenv ("PORT"))), { htonl (INADDR_LOOPBACK) } };
  snprintf (p, sizeof p, "%s/secret", getenv ("HOME"));
  int s = socket (AF_INET, SOCK_STREAM, 0);
  printf ("secret=%d write=%d network=%d fonts=%d\n", !!fopen (p, "r"), !!fopen (strcat (p, "2"), "w"),
	  connect (s, (void *) &a, sizeof a) == 0, !!fopen ("/usr/share/fonts/probe", "r"));
}
"""


class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, body: bytes, kind: str) -> None:
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:
        self.reply(FORM if "form" in self.path else PAGE, "text/html")

    def do_POST(self) -> None:
        self.reply(self.rfile.read(int(self.headers["Content-Length"])), "text/plain")

    def log_message(self, *args: object) -> None:
        pass


def pages(run: list[str], url: str, bad_url: str, shot: pathlib.Path, stop: Callable[[str], None]) -> dict[str, bool]:
    """Open windows with the command RUN and report what works.  STOP ends the programs with an argument."""
    ok: dict[str, bool] = {}
    log = shot.with_suffix(".log")

    def wait(pattern: str, start: int, seconds: float) -> str:
        """The first line after START in the log of the window that has PATTERN."""
        end = time.time() + seconds
        while time.time() < end:
            for line in (log.read_text(errors="replace")[start:] if log.exists() else "").splitlines():
                if re.search(pattern, line):
                    return line.removeprefix("title ")
            time.sleep(0.2)
        return ""

    def window(address: str, pattern: str, seconds: float = 40) -> str:
        start, seen = time.time(), len(log.read_text(errors="replace")) if log.exists() else 0
        subprocess.Popen([*run, address, "/tmp/profile", "40,30,900,600", "Test"])
        title = wait(pattern, seen, seconds)
        print(f"      {time.time() - start:4.1f} s  {title or 'NOT ' + pattern}", flush=True)
        return title

    title = window(url + "?first", r"echo=|failed")
    ok["scripts, storage and requests"] = "drawn=238 visits=1 stored=kept hash=32 echo=sent" in title
    time.sleep(1.5)
    subprocess.run(["import", "-window", "root", str(shot)])
    # The word and the orange box of the page: pixels, not only a title.
    colours = subprocess.run(["convert", str(shot), "-unique-colors", "txt:-"], capture_output=True, text=True).stdout
    ok["the page is drawn"] = "#EE8800" in colours.upper() and colours.count("\n") > 10
    ok["windows share a session"] = bool(window(url + "?second", r"visits=2"))
    seen = len(log.read_text(errors="replace"))
    stop("?second")
    ok["a window ends with its program"] = wait(r"^windows 1$", seen, 10) != ""
    seen = len(log.read_text(errors="replace"))
    stop("/?first")
    wait(r"^windows 0$", seen, 10)
    window(url + "?form", r"form ready")
    time.sleep(1)
    subprocess.run(["xdotool", "mousemove", "300", "110", "click", "1"])  # the window is at 40,30
    time.sleep(0.5)
    seen = len(log.read_text(errors="replace"))
    subprocess.run(["xdotool", "type", "--delay", "40", TYPED])
    ok["typing arrives"] = wait("typed=" + re.escape(urllib.parse.quote(TYPED, safe="@")) + "$", seen, 10) != ""
    if not ok["typing arrives"]:
        subprocess.run(["import", "-window", "root", str(shot.with_suffix(".typing.png"))])
        print("      typed:", log.read_text(errors="replace")[seen:].splitlines()[-3:], subprocess.run(["xdotool", "getwindowfocus"], capture_output=True, text=True))
    ok["https"] = any(window(f"https://{host}/", rf"{host} . .*{word}") for host, word in (("example.com", "Example Domain"), ("www.debian.org", "Debian")))
    ok["bad certificates are refused"] = bool(window(bad_url, r"certificate of this site is not valid"))
    return ok


def confined(runtime: pathlib.Path, port: int) -> bool:
    """Run a program in the place of the process of web pages and see what it can reach."""
    with tempfile.TemporaryDirectory(dir=pathlib.Path.home()) as d:
        top = pathlib.Path(d)
        (top / "lib/web/exec").mkdir(parents=True), (top / "lib/web/real").mkdir()
        for lib in (runtime / "lib").glob("*.so*"):
            if lib.name.startswith(("ld-linux", "libc.so")):
                shutil.copy2(lib, top / "lib")
        for name in ("WebKitWebProcess", "WebKitNetworkProcess"):
            shutil.copy2(runtime / "lib/web/exec" / name, top / "lib/web/exec")
        (top / "secret").write_text("x")
        (top / "p.c").write_text(PROBE)
        out = {}
        for name in ("WebKitWebProcess", "WebKitNetworkProcess"):
            subprocess.check_call(["gcc", str(top / "p.c"), "-o", str(top / "lib/web/real" / name)])
            (top / "work").mkdir(exist_ok=True)
            home = {**os.environ, "HOME": "/tmp/probe-home", "PORT": str(port)}
            pathlib.Path("/tmp/probe-home").mkdir(exist_ok=True)
            pathlib.Path("/tmp/probe-home/secret").write_text("x")
            out[name] = subprocess.run([str(top / "lib/web/exec" / name)], cwd=top / "work", env=home, capture_output=True, text=True).stdout
        print("      web pages:", out["WebKitWebProcess"].strip(), "| network:", out["WebKitNetworkProcess"].strip())
        # Without the second line the first would prove nothing.
        return "secret=0 write=0 network=0" in out["WebKitWebProcess"] and "secret=1 write=1 network=1" in out["WebKitNetworkProcess"]


def main() -> int:
    given, out, images = pathlib.Path(sys.argv[1]).resolve(), pathlib.Path(sys.argv[2]).resolve(), sys.argv[3:] or IMAGES
    out.mkdir(parents=True, exist_ok=True)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    bad = 0
    with tempfile.TemporaryDirectory(prefix="emacs-os-web-") as d:
        subprocess.check_call(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=localhost", "-days", "2",
                               "-addext", "subjectAltName=DNS:localhost", "-keyout", f"{d}/key", "-out", f"{d}/cert"], stderr=subprocess.DEVNULL)
        unknown = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(f"{d}/cert", f"{d}/key")
        unknown.socket = tls.wrap_socket(unknown.socket, server_side=True)
        threading.Thread(target=unknown.serve_forever, daemon=True).start()
        if given.is_file():
            subprocess.check_call(["cp", str(given), f"{d}/emacs-os"])
            subprocess.check_call([f"{d}/emacs-os", "--selftest"], env={**os.environ, "EMACS_OS_DATA": f"{d}/data"})
            given = next(pathlib.Path(d).rglob(".emacs-os-bundle.sha256")).parent
        ok = confined(given, port)
        bad += not ok
        print("OK   " if ok else "FAIL ", "web pages reach neither files nor network by themselves", flush=True)
        for image in images:
            if subprocess.run(["docker", "pull", "-q", image], capture_output=True).returncode:
                print("SKIP ", image)
                continue
            name = re.sub(r"\W", "-", image)
            # Every desktop has fonts.  The X server needs the shared memory of its programs.
            box = subprocess.check_output(["docker", "run", "-d", "--rm", "--init", "--network", "host", "--ipc", "host", "-e", "DISPLAY",
                                           "-e", f"EMACS_OS_WEB_DEBUG=/out/web-{name}.log", "-v", f"{out}:/out",
                                           "-v", "/tmp/.X11-unix:/tmp/.X11-unix", "-v", f"{given}:/runtime:ro",
                                           "-v", "/usr/share/fonts:/usr/share/fonts:ro", "-v", "/etc/fonts:/etc/fonts:ro",
                                           image, "sleep", "600"], text=True).strip()
            print(f"      {image}", flush=True)
            log = out / f"web-{name}.log"
            log.touch()
            log.chmod(0o666)  # The container writes it as root.
            try:
                run = ["docker", "exec", "-i", box, "/runtime/bin/emacs-os-webview"]
                def programs() -> str:
                    return subprocess.run(["docker", "top", box, "-o", "pid,args"], capture_output=True, text=True).stdout

                def stop(word: str) -> None:
                    for line in programs().splitlines():
                        if word in line:
                            subprocess.run(["sudo", "kill", "-9", line.split()[0]])

                result = pages(run, f"http://127.0.0.1:{port}/", f"https://localhost:{unknown.server_address[1]}/", out / f"web-{name}.png", stop)
                subprocess.run([*run, "--quit", "/tmp/profile"], timeout=20)
                left = programs()
                result["it ends when told to"] = "WebKit" not in left and "real/emacs-os-webview" not in left
            finally:
                subprocess.run(["docker", "kill", box], capture_output=True)
            failed = [k for k, v in result.items() if not v]
            bad += bool(failed)
            print("FAIL " if failed else "OK   ", image, "; ".join(failed), flush=True)
            if failed:
                subprocess.run(["sudo", "tail", "-c", "2500", str(out / f"web-{name}.log")])
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
