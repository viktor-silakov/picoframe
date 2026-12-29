#!/usr/bin/env python3
"""Headless E2E checks for the native WKWebView viewer.

1. H.264 and HEVC streams are negotiated, sent and decoded (the codec in the
   SDP answer must match the codec the host encodes).
2. A viewer opened on a non-loopback URL can reach the native bridge. The same
   gate serves clipboard, window title and audio preference messages.
3. Only the exact origin the viewer opened gets the bridge: a redirect to
   another port and a foreign iframe are rejected.
4. Screenshots, recordings and files from the host are written to Downloads
   (a temporary home here), also above the 4 MiB clipboard limit. Existing files
   are kept and links to another origin are refused.

Set PICOFRAME_BIN to test another build.
"""
from __future__ import annotations

import http.server
import json
import os
import re
import shutil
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
            deadline = time.time() + 30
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


def home_env(home: str) -> dict:
    """Point the viewer's Downloads folder at a temporary home."""
    os.makedirs(os.path.join(home, "Downloads"))
    return {**os.environ, "HOME": home, "CFFIXED_USER_HOME": home}


def wait_events(log, count: int, seconds: float) -> list[str]:
    deadline = time.time() + seconds
    while True:
        log.seek(0)
        events = re.findall(r"event=(save_\w+)", log.read())
        if len(events) >= count or time.time() > deadline:
            return events
        time.sleep(0.3)


def run_download_case(ip: str) -> list[str]:
    """Click download links on a page from the opened origin; return the problems."""
    page = b"""<script>
const say = (e) => webkit.messageHandlers.picoframeDiag.postMessage({event: e});
let n = 0;
window.__picoframeNativeDownloads.onDone = (ok) => { say('save_' + (ok ? 'ok' : 'fail')); step(); };
const click = (href, name) => { const a = document.createElement('a'); a.href = href; a.download = name; document.body.append(a); a.click(); };
const blob = () => URL.createObjectURL(new Blob([new Uint8Array(6 * 1024 * 1024).fill(65)]));
const steps = [() => click(blob(), 'big.png'), () => click(blob(), '../../big.png'), () => click('/file', 'host.txt'),
  () => { click('FOREIGN/file', 'foreign.txt'); setTimeout(() => say('save_end'), 1500); }];
function step() { const s = steps[n++]; if (s) s(); }
addEventListener('load', step);
</script><body></body>"""

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            body = b"from host" if self.path == "/file" else page.replace(b"FOREIGN", foreign)
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream" if self.path == "/file" else "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    servers = [http.server.ThreadingHTTPServer((ip, 0), Handler) for _ in range(2)]
    foreign = f"http://{ip}:{servers[1].server_address[1]}".encode()
    for srv in servers:
        threading.Thread(target=srv.serve_forever, daemon=True).start()
    with tempfile.TemporaryFile("w+") as log, tempfile.TemporaryDirectory() as home:
        downloads = os.path.join(home, "Downloads")
        env = home_env(home)
        with open(os.path.join(downloads, "big.png"), "w") as f:
            f.write("mine")
        viewer = subprocess.Popen(
            [BIN, "view", f"http://{ip}:{servers[0].server_address[1]}/", "--title", "e2e-viewer", "--headless"],
            stdout=subprocess.DEVNULL, stderr=log, env=env,
        )
        events = wait_events(log, 4, 15)
        stop(viewer)
        for srv in servers:
            srv.shutdown()
            srv.server_close()
        found = {n: os.path.getsize(os.path.join(downloads, n)) for n in sorted(os.listdir(downloads))}
        problems = []
        if events != ["save_ok"] * 3 + ["save_end"]:
            problems.append(f"events {events}")
        if found.pop("big.png", 0) != 4:
            problems.append("an existing file was changed")
        if found.pop("host.txt", 0) != 9:
            problems.append("host file is missing")
        if sorted(found.values()) != [6 * 1024 * 1024] * 2:
            problems.append(f"unexpected files {found}")
        for name in found:
            if subprocess.run(["xattr", "-p", "com.apple.quarantine", os.path.join(downloads, name)],
                              capture_output=True).returncode:
                problems.append(f"{name} has no quarantine mark")
        return problems


def run_capture_case(ip: str) -> list[str]:
    """Press Screenshot and Record in the real viewer page; return the problems."""
    port, token = pick_free_port(), secrets.token_hex(8)
    with tempfile.TemporaryFile("w+") as log, tempfile.TemporaryDirectory() as home:
        web, downloads = os.path.join(home, "web"), os.path.join(home, "Downloads")
        env = home_env(home)
        shutil.copytree(WEB, web)
        with open(os.path.join(web, "app.js"), "a") as f:
            f.write("""
;(() => {
  const say = (e) => webkit.messageHandlers.picoframeDiag.postMessage({event: e});
  const video = document.getElementById('screen'), toast = document.getElementById('transferToast');
  let stage = 0;
  const press = (id) => { const b = document.getElementById(id); if (!b) window.__picoframeNativeActions.toggleStream(); return b ? (b.click(), true) : false; };
  setInterval(() => {
    const saved = !toast.hidden && toast.textContent.includes('Saved to Downloads');
    if (stage === 0 && video.videoWidth > 0 && press('screenshotBtn')) stage = 1;
    else if (stage === 1 && toast.textContent.includes('.png') && saved) { say('save_png'); if (press('recordBtn')) stage = 2; }
    else if (stage === 2) { stage = 3; setTimeout(() => { press('recordBtn'); stage = 4; }, 2500); }
    else if (stage === 4 && /\\.(mp4|webm)/.test(toast.textContent) && saved) { say('save_rec'); stage = 5; }
  }, 400);
})();
""")
        host = subprocess.Popen(
            [BIN, "start", "--bind", ip, "--port", str(port), "--token", token, "--web-dir", web],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        time.sleep(2)
        viewer = subprocess.Popen(
            [BIN, "view", f"http://{ip}:{port}/?token={token}", "--title", "e2e-viewer", "--headless"],
            stdout=subprocess.DEVNULL, stderr=log, env=env,
        )
        events = wait_events(log, 2, 60)
        stop(viewer)
        stop(host)
        problems = [] if events == ["save_png", "save_rec"] else [f"events {events}"]
        heads = {}
        for name in os.listdir(downloads):
            with open(os.path.join(downloads, name), "rb") as f:
                heads[name.rsplit(".", 1)[-1]] = f.read(12)
        if not heads.get("png", b"").startswith(b"\x89PNG"):
            problems.append("no valid PNG")
        if heads.get("mp4", b"")[4:8] != b"ftyp" and not heads.get("webm", b"").startswith(b"\x1aE\xdf\xa3"):
            problems.append("no valid recording")
        return problems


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
    for name, case in (("page downloads", run_download_case), ("Screenshot and Record", run_capture_case)):
        problems = case(ip or "127.0.0.1")
        failed += bool(problems)
        print(f"{'FAIL' if problems else 'PASS'}: files saved: {name}{': ' + '; '.join(problems) if problems else ''}")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
