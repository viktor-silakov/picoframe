#!/usr/bin/env python3
"""Headless E2E checks for the native WKWebView viewer.

1. H.264 and HEVC streams are negotiated, sent and decoded (the codec in the
   SDP answer must match the codec the host encodes).
2. A viewer opened on a non-loopback URL can reach the native bridge. The same
   gate serves clipboard, window title and audio preference messages.
3. Only the exact origin the viewer opened gets the bridge: a redirect to
   another port and a foreign iframe are rejected.

Set PICOFRAME_BIN to test another build.
"""
from __future__ import annotations

import http.server
import json
import os
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.environ.get("PICOFRAME_BIN") or os.path.join(
    ROOT, "dist", "PicoFrame.app", "Contents", "MacOS", "picoframe"
)
WEB = os.path.join(os.path.dirname(os.path.dirname(BIN)), "Resources", "Web")
DIAG = re.compile(r"\[viewer-diag\] w=(\d+) .*?decoded=(-?\d+) pkts=(-?\d+)")


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def lan_ip() -> str:
    """Local address of the default route. Nothing is sent."""
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        try:
            s.connect(("192.0.2.1", 9))
            ip = s.getsockname()[0]
        except OSError:
            return ""
    return "" if ip.startswith("127.") else ip


def stop(proc: subprocess.Popen) -> None:
    proc.terminate()
    try:
        proc.wait(timeout=4)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


def run_case(ip: str, codec: str) -> dict:
    port, token = pick_free_port(), secrets.token_hex(8)
    base = f"http://{ip}:{port}"

    def get(path: str) -> dict:
        req = urllib.request.Request(base + path, headers={"Cookie": f"tr_direct={token}"})
        with urllib.request.urlopen(req, timeout=3) as r:
            return json.loads(r.read().decode())

    host = subprocess.Popen(
        [BIN, "start", "--bind", ip, "--port", str(port), "--token", token, "--web-dir", WEB],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    viewer = None
    out = {"codec": "", "sent": 0, "diag": 0, "w": 0, "decoded": -1}
    with tempfile.TemporaryFile("w+") as log:
        try:
            for _ in range(40):
                try:
                    get("/api/status")
                    break
                except Exception:
                    time.sleep(0.2)
            else:
                raise RuntimeError("host did not start")
            viewer = subprocess.Popen(
                [BIN, "view", f"{base}/?token={token}&codec={codec}", "--title", "e2e-viewer", "--headless"],
                stdout=subprocess.DEVNULL, stderr=log,
            )
            deadline = time.time() + 11
            while time.time() < deadline:
                time.sleep(0.5)
                try:
                    sessions = get("/api/status").get("sessions") or []
                    if sessions:
                        st = get(f"/api/sessions/{sessions[0]['id']}/stats")
                        out["codec"], out["sent"] = st.get("codec", ""), st.get("framesSent") or 0
                except OSError:
                    pass  # the viewer may replace its session between the two requests
                log.seek(0)
                snaps = DIAG.findall(log.read())
                out["diag"] = len(snaps)
                if snaps:
                    out["w"], out["decoded"] = int(snaps[-1][0]), int(snaps[-1][1])
                if out["w"] > 0 and out["decoded"] > 0 and out["sent"] > 0:
                    break
        finally:
            if viewer is not None:
                stop(viewer)
            stop(host)
    return out


def run_bridge_case(ip: str, mode: str) -> bool:
    """Serve a page that calls the native bridge; True if the bridge accepted it.

    own:      the page comes from the URL the viewer opened
    redirect: the opened URL redirects to the same host on another port
    iframe:   the opened page embeds a page from another port
    """
    call = (b"<script>setInterval(()=>webkit.messageHandlers.picoframeDiag.postMessage("
            b"{event:'probe_" + mode.encode() + b"'}),200)</script>")
    ports: dict[str, int] = {}

    def serve(respond) -> http.server.ThreadingHTTPServer:
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                code, headers, body = respond()
                self.send_response(code)
                for k, v in headers.items():
                    self.send_header(k, v)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        srv = http.server.ThreadingHTTPServer((ip, 0), Handler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        return srv

    html = {"Content-Type": "text/html"}
    other = serve(lambda: (200, html, call))
    ports["other"] = other.server_address[1]
    foreign = f"http://{ip}:{ports['other']}/"
    if mode == "own":
        opened = serve(lambda: (200, html, call))
    elif mode == "redirect":
        opened = serve(lambda: (302, {"Location": foreign}, b""))
    else:
        opened = serve(lambda: (200, html, f'<iframe src="{foreign}"></iframe>'.encode()))
    with tempfile.TemporaryFile("w+") as log:
        viewer = subprocess.Popen(
            [BIN, "view", f"http://{ip}:{opened.server_address[1]}/", "--title", "e2e-viewer", "--headless"],
            stdout=subprocess.DEVNULL, stderr=log,
        )
        time.sleep(4)
        stop(viewer)
        for srv in (opened, other):
            srv.shutdown()
            srv.server_close()
        log.seek(0)
        return f"event=probe_{mode}" in log.read()


def main() -> int:
    if not os.path.isfile(BIN):
        print("ERROR: missing binary; run ./build-app.sh first", file=sys.stderr)
        return 2
    cases = [("loopback H.264", "127.0.0.1", "h264"), ("loopback HEVC", "127.0.0.1", "h265")]
    ip = lan_ip()
    if ip:
        cases.append(("LAN URL H.264", ip, "h264"))
    else:
        print("SKIP: LAN URL case, no non-loopback IPv4 address")
    failed = 0
    for name, addr, codec in cases:
        r = run_case(addr, codec)
        want = "hevc" if codec == "h265" else "h264"
        ok = r["codec"] == want and r["sent"] > 0 and r["w"] > 0 and r["decoded"] > 0
        failed += not ok
        print(f"{'PASS' if ok else 'FAIL'}: {name}: host codec={r['codec']} framesSent={r['sent']} "
              f"bridge messages={r['diag']} decoded={r['decoded']}")
    for mode, allowed in (("own", True), ("redirect", False), ("iframe", False)):
        ok = run_bridge_case(ip or "127.0.0.1", mode) == allowed
        failed += not ok
        print(f"{'PASS' if ok else 'FAIL'}: native bridge {'accepts' if allowed else 'rejects'} page: {mode}")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
