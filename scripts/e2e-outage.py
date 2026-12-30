#!/usr/bin/env python3
"""Headless E2E: the native viewer must recover by itself after a long outage.

1. The host is away longer than the fast retry phase (shortened to 3 s here).
2. The streamed display is gone when the network returns.
3. Someone presses Reconnect while the host is still away.
4. The same as 2 with an Auto-Fit display, which the host removes with its session:
   the viewer must create a new one.

A local proxy plays the outage and the displays, so no virtual display is
created on this Mac. Set PICOFRAME_WEB to test other web assets.
"""
from __future__ import annotations

import http.client
import http.server
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("PICOFRAME_BIN") or os.path.join(
    ROOT, "dist", "PicoFrame.app", "Contents", "MacOS", "picoframe"
)
WEB = os.environ.get("PICOFRAME_WEB") or os.path.join(ROOT, "web")
ENABLE_AUTO_FIT = """
;(() => {
  let done = false;
  setInterval(() => {
    if (done || !(document.getElementById('screen').videoWidth > 0)) return;
    const box = document.getElementById('autoFitVirtualToggle');
    if (box) { done = true; box.click(); } else document.getElementById('displayButton').click();
  }, 500);
})();
"""
PRESS_RECONNECT = """
;(() => {
  let done = false;
  setInterval(() => {
    const button = document.getElementById('reconnect');
    if (!done && !button.hidden) { done = true; button.click(); }
  }, 300);
})();
"""


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def stop(proc: subprocess.Popen) -> None:
    proc.terminate()
    try:
        proc.wait(timeout=4)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


class Proxy:
    """Forwards to the host. Every display it shows is really the main display."""

    def __init__(self, host_port: int):
        self.host_port = host_port
        self.down = False
        self.real: dict | None = None  # the main display, as the host reports it
        self.fakes: list[str] = []     # display ids that exist now
        self.created = 0               # displays created by the viewer
        self.offers: list[tuple[str, int]] = []
        proxy = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def handle_any(self):
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                if proxy.down:
                    self.close_connection = True
                    self.connection.close()
                    return
                code, ctype, out = proxy.answer(self.command, self.path, body, self.headers)
                self.send_response(code)
                self.send_header("Content-Type", ctype)
                self.send_header("Cache-Control", "no-store")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

            do_GET = do_POST = do_DELETE = handle_any

            def log_message(self, *args):
                pass

        class Server(http.server.ThreadingHTTPServer):
            def handle_error(self, request, client_address):
                pass  # dropped connections are part of the test

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def forward(self, method: str, path: str, body: bytes = b"", ctype: str = "") -> tuple[int, str, bytes]:
        con = http.client.HTTPConnection("127.0.0.1", self.host_port, timeout=20)
        try:
            con.request(method, path, body or None, {"Content-Type": ctype} if ctype else {})
            r = con.getresponse()
            return r.status, r.getheader("Content-Type") or "text/plain", r.read()
        finally:
            con.close()

    def status(self) -> dict:
        return json.loads(self.forward("GET", "/api/status")[2])

    def shown(self, did: str) -> dict:
        return {**self.real, "id": did, "name": f"Fake {did}", "primary": did == self.fakes[0], "isVirtual": did[0] == "8"}

    def answer(self, method: str, path: str, body: bytes, headers) -> tuple[int, str, bytes]:
        js = "application/json"
        if path.startswith("/api/displays"):
            if method == "POST" and path == "/api/displays":
                self.created += 1
                self.fakes.append(f"8000{self.created}")
                return 200, js, json.dumps(self.shown(self.fakes[-1])).encode()
            did = path.split("/")[3]
            if did in self.fakes:
                return 200, js, json.dumps(self.shown(did)).encode()
            return 404, js, b'{"error":"Display not found.","code":"DISPLAY_NOT_FOUND"}'
        did = ""
        if path == "/api/offer":
            req = json.loads(body)
            did = req["displayID"]
            if did in self.fakes:
                req["displayID"] = self.real["id"]
            body = json.dumps(req).encode()
        code, ctype, out = self.forward(method, path, body, headers.get("Content-Type") or "")
        if path == "/api/offer":
            self.offers.append((did, code))
        if path == "/api/status" and self.fakes:
            st = json.loads(out)
            st["displays"] = [self.shown(d) for d in self.fakes]
            out = json.dumps(st).encode()
        elif ctype.startswith("text/html") and self.fakes:
            # The page can carry the first status inline. Make the viewer ask for it.
            out = re.sub(rb"window\.__trInitialStatus=.*?</script>", b"</script>", out, flags=re.S)
        return code, ctype, out


def wait_for(check, seconds: float):
    end = time.time() + seconds
    while time.time() < end:
        try:
            value = check()
            if value:
                return value
        except OSError:
            pass
        time.sleep(0.3)
    return None


def run_case(kind: str) -> str:
    """Return "" when the viewer recovered, otherwise the problem."""
    host_port, tcp_port = pick_free_port(), pick_free_port()
    with tempfile.TemporaryDirectory() as tmp:
        web = os.path.join(tmp, "web")
        shutil.copytree(WEB, web)
        path = os.path.join(web, "session.js")
        with open(path) as f:
            src = f.read()
        fast = src.replace("= 120000;", "= 3000;").replace("= 15000;", "= 2000;")
        if fast == src:
            return "cannot shorten the retry phase in session.js"
        with open(path, "w") as f:
            f.write(fast)
        extra = {"auto-fit": ENABLE_AUTO_FIT, "button": PRESS_RECONNECT}.get(kind)
        if extra:
            with open(os.path.join(web, "app.js"), "a") as f:
                f.write(extra)

        def start_host() -> subprocess.Popen:
            return subprocess.Popen(
                [BIN, "start", "--bind", "127.0.0.1", "--port", str(host_port),
                 "--tcp-media-port", str(tcp_port), "--web-dir", web],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )

        host, viewer, proxy = start_host(), None, Proxy(host_port)

        def streaming(old: str = "") -> str:
            for s in proxy.status().get("sessions") or []:
                if s["id"] != old and s.get("dtlsEstablished"):
                    st = json.loads(proxy.forward("GET", f"/api/sessions/{s['id']}/stats")[2])
                    if (st.get("framesSent") or 0) > 0:
                        return s["id"]
            return ""

        try:
            if not wait_for(lambda: proxy.status(), 10):
                return "host did not start"
            if kind in ("display", "auto-fit"):
                displays = proxy.status()["displays"]
                proxy.real = next((d for d in displays if d.get("primary")), displays[0])
                proxy.fakes = ["70001"]
            viewer = subprocess.Popen(
                [BIN, "view", f"http://127.0.0.1:{proxy.port}/?tcpPort={tcp_port}",
                 "--title", "e2e-outage", "--headless"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            first = wait_for(streaming, 30)
            if first and kind == "auto-fit":
                first = wait_for(lambda: proxy.offers[-1] == ("80001", 200) and streaming(), 30)
            if not first:
                return f"no first session, offers {proxy.offers}"
            time.sleep(1)

            proxy.down = True
            if kind in ("restart", "button"):
                stop(host)
                time.sleep(20)  # the viewer needs up to 12 s to notice and give up
                host = start_host()
                wait_for(lambda: proxy.status(), 10)
            else:
                proxy.forward("DELETE", f"/api/sessions/{first}")
                time.sleep(2)
                proxy.fakes = ["70002"]
            proxy.down = False

            if not wait_for(lambda: streaming(first), 40):
                return f"no new session, offers {proxy.offers}"
            want = {"display": "70002", "auto-fit": "80002"}.get(kind)
            if want and proxy.offers[-1] != (want, 200):
                return f"wrong display, offers {proxy.offers}"
            return ""
        finally:
            if viewer is not None:
                stop(viewer)
            stop(host)
            proxy.server.shutdown()
            proxy.server.server_close()


def main() -> int:
    if not os.path.isfile(BIN):
        print("ERROR: missing binary; run ./build-app.sh first", file=sys.stderr)
        return 2
    failed = 0
    for kind, name in (("restart", "long outage"), ("button", "Reconnect pressed during the outage"), ("display", "display is gone"), ("auto-fit", "Auto-Fit display is gone")):
        problem = run_case(kind)
        failed += bool(problem)
        print(f"{'FAIL' if problem else 'PASS'}: {name}{': ' + problem if problem else ''}", flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
