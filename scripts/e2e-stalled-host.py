#!/usr/bin/env python3
"""Headless E2E: a host that does not answer must not leave a blank viewer.

1. A server accepts the connection and sends nothing: the viewer says so within 10 s.
2. Nothing listens at the address: the viewer says so and connects when the host starts.
3. macOS does not answer display queries on the host: the page and /api/status still
   arrive, the page explains the problem, and the stream starts when macOS recovers.

For case 3 a small library, compiled here, delays CGGetActiveDisplayList in the test host.
Set PICOFRAME_BIN to test another build.
"""
from __future__ import annotations

import json
import os
import queue
import shutil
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
WEB = os.environ.get("PICOFRAME_WEB") or os.path.join(ROOT, "web")
STALL = """
#include <CoreGraphics/CoreGraphics.h>
#include <stdlib.h>
#include <unistd.h>
static CGError stalled(uint32_t max, CGDirectDisplayID *ids, uint32_t *count) {
    while (access(getenv("E2E_STALL_FILE"), F_OK) == 0) usleep(50000);
    return CGGetActiveDisplayList(max, ids, count);
}
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *a, *b; } swap = {
    (const void *)stalled, (const void *)CGGetActiveDisplayList };
"""


# The viewer prints the last page error to stderr. Send the visible message the same way.
REPORT = """
;setInterval(() => {
  if (document.getElementById('connection').hidden) return;
  const message = document.getElementById('connectionTitle').textContent;
  window.dispatchEvent(new ErrorEvent('error', { message }));
}, 500);
"""


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def stop(proc: subprocess.Popen | None) -> None:
    if proc is None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=4)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()


class Viewer:
    def __init__(self, port: int, tcp_port: int = 0):
        self.lines: queue.Queue[str] = queue.Queue()
        url = f"http://127.0.0.1:{port}/" + (f"?tcpPort={tcp_port}" if tcp_port else "")
        self.proc = subprocess.Popen(
            [BIN, "view", url, "--title", "e2e-stalled", "--headless"],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
        )
        threading.Thread(target=self.read, daemon=True).start()

    def read(self) -> None:
        for line in self.proc.stderr:
            self.lines.put(line)

    def wait_line(self, text: str, seconds: float) -> bool:
        end = time.time() + seconds
        while (left := end - time.time()) > 0:
            try:
                if text in self.lines.get(timeout=left):
                    return True
            except queue.Empty:
                break
        return False


def start_host(port: int, tcp_port: int, web: str = WEB, env: dict | None = None) -> subprocess.Popen:
    return subprocess.Popen(
        [BIN, "start", "--bind", "127.0.0.1", "--port", str(port),
         "--tcp-media-port", str(tcp_port), "--web-dir", web],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env,
    )


def get(port: int, path: str, timeout: float = 5) -> bytes:
    with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=timeout) as r:
        return r.read()


def wait_stream(port: int, seconds: float) -> bool:
    end = time.time() + seconds
    while time.time() < end:
        try:
            for s in json.loads(get(port, "/api/status")).get("sessions") or []:
                if s.get("dtlsEstablished") and json.loads(get(port, f"/api/sessions/{s['id']}/stats")).get("framesSent"):
                    return True
        except OSError:
            pass
        time.sleep(0.3)
    return False


def case_silent() -> str:
    with socket.socket() as server:
        server.bind(("127.0.0.1", 0))
        server.listen(16)
        viewer = Viewer(server.getsockname()[1])
        try:
            return "" if viewer.wait_line('notice="The other Mac is not answering"', 10) else "no message after 10 s"
        finally:
            stop(viewer.proc)


def case_closed() -> str:
    port, tcp_port = pick_free_port(), pick_free_port()
    viewer, host = Viewer(port, tcp_port), None
    try:
        if not viewer.wait_line('notice="Cannot reach the other Mac"', 10):
            return "no message after 10 s"
        host = start_host(port, tcp_port)
        if not viewer.wait_line("page_loaded", 15):
            return "the page did not open after the host started"
        return "" if wait_stream(port, 20) else "no stream after the host started"
    finally:
        stop(viewer.proc)
        stop(host)


def case_displays() -> str:
    port, tcp_port = pick_free_port(), pick_free_port()
    with tempfile.TemporaryDirectory() as tmp:
        web, lib, flag = (os.path.join(tmp, n) for n in ("web", "stall.dylib", "stall"))
        shutil.copytree(WEB, web)
        with open(os.path.join(web, "session.js")) as f:
            src = f.read()
        with open(os.path.join(web, "session.js"), "w") as f:
            f.write(src.replace("= 15000;", "= 2000;"))
        with open(os.path.join(web, "app.js"), "a") as f:
            f.write(REPORT)
        subprocess.run(["clang", "-x", "c", "-", "-dynamiclib", "-framework", "CoreGraphics", "-o", lib],
                       input=STALL, text=True, check=True)
        open(flag, "w").close()
        host = start_host(port, tcp_port, web, {**os.environ, "DYLD_INSERT_LIBRARIES": lib, "E2E_STALL_FILE": flag})
        viewer = None
        try:
            for _ in range(50):
                try:
                    get(port, "/api/control-state", 1)
                    break
                except OSError:
                    time.sleep(0.2)
            for path in ("/", "/app.js", "/api/status"):
                began = time.time()
                try:
                    body = get(port, path)
                except OSError as e:
                    return f"{path} did not arrive: {e}"
                if time.time() - began > 3:
                    return f"{path} took {time.time() - began:.1f} s"
            status = json.loads(body)
            if status["displays"] or not status.get("displaysStalled"):
                return f"status does not report the stall: {status.get('displaysStalled')}"
            viewer = Viewer(port, tcp_port)
            if not viewer.wait_line("page_loaded", 10):
                return "the page did not open"
            if not viewer.wait_line("macOS on this device is not answering", 10):
                return "the page does not explain the problem"
            os.unlink(flag)
            return "" if wait_stream(port, 30) else "no stream after macOS recovered"
        finally:
            if os.path.exists(flag):
                os.unlink(flag)
            if viewer:
                stop(viewer.proc)
            stop(host)


def main() -> int:
    if not os.path.isfile(BIN):
        print("ERROR: missing binary; run ./build-app.sh first", file=sys.stderr)
        return 2
    failed = 0
    for name, case in (("silent host", case_silent), ("closed host", case_closed), ("macOS display queries stall", case_displays)):
        problem = case()
        failed += bool(problem)
        print(f"{'FAIL' if problem else 'PASS'}: {name}{': ' + problem if problem else ''}", flush=True)
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
