#!/usr/bin/env python3
"""Local E2E reconnect test for PicoFrame host + native WKWebView viewer.

Verifies:
1. Native viewer connects to local host and receives video frames (session 1).
2. Host drops session 1 via DELETE /api/sessions/<id> (simulating reaper/reset).
3. Native viewer detects the dead session via liveness probe and auto-reconnects
   to session 2 with DTLS established and video frames flowing again.
"""
import json
import os
import socket
import subprocess
import sys
import time
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(ROOT, "dist", "PicoFrame.app", "Contents", "MacOS", "picoframe")
WEB = os.path.join(ROOT, "dist", "PicoFrame.app", "Contents", "Resources", "Web")


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


HTTP_PORT = pick_free_port()
TCP_PORT = pick_free_port()
BASE_URL = f"http://127.0.0.1:{HTTP_PORT}"


def get_json(path: str) -> dict:
    with urllib.request.urlopen(BASE_URL + path, timeout=3) as r:
        return json.loads(r.read().decode())


def main() -> int:
    if not os.path.isfile(BIN):
        print(f"ERROR: missing binary {BIN}; run ./build-app.sh first", file=sys.stderr)
        return 2

    host = subprocess.Popen(
        [
            BIN, "start",
            "--bind", "127.0.0.1",
            "--port", str(HTTP_PORT),
            "--tcp-media-port", str(TCP_PORT),
            "--web-dir", WEB,
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    viewer = None
    try:
        # Wait for host HTTP
        for _ in range(30):
            try:
                get_json("/api/status")
                break
            except Exception:
                time.sleep(0.2)
        else:
            print("FAIL: host did not start", file=sys.stderr)
            return 1

        viewer = subprocess.Popen(
            [BIN, "view", f"{BASE_URL}/?tcpPort={TCP_PORT}", "--title", "e2e-reconnect", "--headless"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )

        # 1. Wait for session 1 connected
        sid1 = None
        for i in range(30):
            time.sleep(0.5)
            st = get_json("/api/status")
            sessions = st.get("sessions", [])
            if sessions and sessions[0].get("dtlsEstablished"):
                sid1 = sessions[0]["id"]
                print(f"[{(i + 1) * 0.5:.1f}s] Session 1 connected: {sid1}")
                break
        if not sid1:
            print("FAIL: session 1 did not connect", file=sys.stderr)
            return 1

        time.sleep(1.5)
        st1 = get_json(f"/api/sessions/{sid1}/stats")
        print(f"Session 1 stats: framesSent={st1.get('framesSent')} packetsRecv={st1.get('packetsRecv')}")
        if (st1.get("framesSent") or 0) <= 0:
            print("FAIL: session 1 sent 0 frames", file=sys.stderr)
            return 1

        # 2. Drop session 1 on host
        req = urllib.request.Request(f"{BASE_URL}/api/sessions/{sid1}", method="DELETE")
        with urllib.request.urlopen(req, timeout=3) as r:
            r.read()
        print(f"Dropped {sid1} on host; waiting for auto-reconnect...")

        # 3. Verify auto-reconnect to session 2 within 12s
        sid2 = None
        t0 = time.time()
        while time.time() - t0 < 12.0:
            time.sleep(0.5)
            st = get_json("/api/status")
            sessions = st.get("sessions", [])
            if sessions and sessions[0]["id"] != sid1 and sessions[0].get("dtlsEstablished"):
                sid2 = sessions[0]["id"]
                print(f"[+{time.time() - t0:.1f}s] Session 2 reconnected: {sid2}")
                break
        if not sid2:
            print("FAIL: viewer did not auto-reconnect within 12s", file=sys.stderr)
            return 1

        time.sleep(1.5)
        st2 = get_json(f"/api/sessions/{sid2}/stats")
        print(f"Session 2 stats: framesSent={st2.get('framesSent')} packetsRecv={st2.get('packetsRecv')}")
        if (st2.get("framesSent") or 0) <= 0:
            print("FAIL: session 2 sent 0 frames", file=sys.stderr)
            return 1

        # 4. Verify SIGTERM triggers graceful DELETE /api/sessions/<sid2> (no zombie session)
        viewer.terminate()
        try:
            _, ve = viewer.communicate(timeout=3)
        except subprocess.TimeoutExpired:
            viewer.kill()
            _, ve = viewer.communicate()
        viewer = None
        if ve.strip():
            print("=== viewer stderr ===\n" + ve.strip())

        cleared = False
        t_term = time.time()
        while time.time() - t_term < 2.5:
            st_after = get_json("/api/status")
            if not st_after.get("sessions"):
                cleared = True
                print(f"[+{time.time() - t_term:.2f}s] Session {sid2} cleaned up on SIGTERM")
                break
            time.sleep(0.1)
        if not cleared:
            print(f"FAIL: session {sid2} still active after viewer SIGTERM", file=sys.stderr)
            return 1

        print("PASS: E2E auto-reconnect + SIGTERM graceful session cleanup succeeded")
        return 0
    finally:
        if viewer is not None:
            viewer.terminate()
            try:
                _, ve = viewer.communicate(timeout=3)
            except subprocess.TimeoutExpired:
                viewer.kill()
                _, ve = viewer.communicate()
            if ve.strip():
                print("=== viewer stderr ===\n" + ve.strip())
        host.terminate()
        try:
            host.communicate(timeout=3)
        except subprocess.TimeoutExpired:
            host.kill()
            host.communicate()


if __name__ == "__main__":
    raise SystemExit(main())
