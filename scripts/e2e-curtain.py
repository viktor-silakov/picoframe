#!/usr/bin/env python3
"""Headless E2E for the one-click privacy curtain in the native viewer.

A local proxy answers every curtain request itself and never passes it to the
host, so this test does not cover any display of this Mac.
Set PICOFRAME_WEB to test other web assets.
"""
from __future__ import annotations

import http.client
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import socket

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("PICOFRAME_BIN") or os.path.join(
    ROOT, "dist", "PicoFrame.app", "Contents", "MacOS", "picoframe"
)
WEB = os.environ.get("PICOFRAME_WEB") or os.path.join(ROOT, "web")
SCRIPT = """
;(() => {
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const $ = (id) => document.getElementById(id);
  const until = async (check) => { for (let i = 0; i < 100; i++) { if (check()) return true; await sleep(100); } return false; };
  const say = (name, ok) => fetch('/e2e/' + name + '/' + (ok ? 'ok' : 'fail'), { method: 'POST' });
  const pressed = () => $('curtainButton').getAttribute('aria-pressed') === 'true';
  (async () => {
    while (!($('screen').videoWidth > 0)) await sleep(200);
    await say('button-visible', !$('curtainButton').hidden && !pressed());
    $('curtainButton').click();
    await say('on', await until(() => pressed() && !$('curtainBadge').hidden));
    await sleep(500);
    window.__picoframeNativeActions.toggleStream();
    await until(() => $('curtainGlassToggle'));
    await say('panel-in-sync', $('privacyCurtainToggle').checked && !$('curtainGlassToggle').checked);
    $('curtainGlassToggle').click();
    await sleep(500);
    window.__picoframeNativeActions.toggleCurtain();
    await say('off-from-native', await until(() => !pressed() && $('curtainBadge').hidden));
    await sleep(500);
    $('curtainButton').click();
    await until(pressed);
    await sleep(500);
    await say('exit-on-host', true);
    await say('button-follows-host', await until(() => !pressed()));
    await say('done', true);
  })();
})();
"""
WANT_REQUESTS = [
    {"curtain": True, "curtainGlass": False},
    {"curtainGlass": True},
    {"curtain": False, "curtainGlass": True},
    {"curtain": True, "curtainGlass": True},
]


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
    def __init__(self, host_port: int):
        self.host_port = host_port
        self.active = False
        self.requests: list[dict] = []
        self.results: dict[str, bool] = {}
        proxy = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def handle_any(self):
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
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
                pass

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

    def answer(self, method: str, path: str, body: bytes, headers) -> tuple[int, str, bytes]:
        js = "application/json"
        if path.startswith("/e2e/"):
            _, _, name, result = path.split("/")
            self.results[name] = result == "ok"
            if name == "exit-on-host":
                self.active = False
            return 200, js, b"{}"
        if b"urtain" in body:
            req = json.loads(body)
            if path == "/api/offer":
                return 500, js, b'{"error":"The curtain must not be part of an offer."}'
            self.requests.append(req)
            self.active = req.get("curtain", self.active)
            return 200, js, json.dumps({"audio": False, "curtain": self.active}).encode()
        code, ctype, out = self.forward(method, path, body, headers.get("Content-Type") or "")
        if path.endswith("/stats") and code == 200:
            out = json.dumps({**json.loads(out), "hostCurtainActive": self.active}).encode()
        return code, ctype, out


def main() -> int:
    if not os.path.isfile(BIN):
        print("ERROR: missing binary; run ./build-app.sh first", file=sys.stderr)
        return 2
    host_port, tcp_port = pick_free_port(), pick_free_port()
    failed = False

    def check(name: str, ok: bool, detail: str = "") -> None:
        nonlocal failed
        failed = failed or not ok
        print(f"{'PASS' if ok else 'FAIL'}: {name}{'' if ok else detail}")

    with tempfile.TemporaryDirectory() as tmp:
        web = os.path.join(tmp, "web")
        shutil.copytree(WEB, web)
        with open(os.path.join(web, "app.js"), "a") as f:
            f.write(SCRIPT)
        host = subprocess.Popen(
            [BIN, "start", "--bind", "127.0.0.1", "--port", str(host_port),
             "--tcp-media-port", str(tcp_port), "--web-dir", web],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        proxy, viewer = Proxy(host_port), None
        try:
            for _ in range(40):
                try:
                    proxy.forward("GET", "/api/status")
                    break
                except OSError:
                    time.sleep(0.25)
            viewer = subprocess.Popen(
                [BIN, "view", f"http://127.0.0.1:{proxy.port}/?tcpPort={tcp_port}",
                 "--title", "e2e-curtain", "--headless"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            end = time.time() + 90
            while "done" not in proxy.results and time.time() < end:
                time.sleep(0.3)
            for name in ("button-visible", "on", "panel-in-sync", "off-from-native", "button-follows-host"):
                check(f"curtain {name}", proxy.results.get(name, False), f" {proxy.results}")
            check("curtain requests", proxy.requests == WANT_REQUESTS, f" {proxy.requests}")
        finally:
            if viewer is not None:
                stop(viewer)
            stop(host)
            proxy.server.shutdown()
            proxy.server.server_close()
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
