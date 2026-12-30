#!/usr/bin/env python3
"""Headless E2E security and API checks against the local PicoFrame release binary."""
from __future__ import annotations
import http.client
import json
import os
import socket
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(ROOT, "dist", "PicoFrame.app", "Contents", "MacOS", "picoframe")
WEB = os.path.join(ROOT, "dist", "PicoFrame.app", "Contents", "Resources", "Web")


def pick_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def raw_http(port: int, payload: bytes, timeout: float = 3.0) -> bytes:
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as s:
        s.settimeout(timeout)
        s.sendall(payload)
        chunks = []
        while True:
            try:
                data = s.recv(4096)
                if not data:
                    break
                chunks.append(data)
                if b"\r\n\r\n" in b"".join(chunks):
                    break
            except socket.timeout:
                break
        return b"".join(chunks)


def http_req(port: int, method: str, path: str, headers: dict, body: bytes = b"") -> tuple[int, bytes]:
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
    try:
        conn.request(method, path, body=body, headers=headers)
        resp = conn.getresponse()
        return resp.status, resp.read()
    finally:
        conn.close()


def wait_host(port: int, extra_headers: dict | None = None) -> None:
    for _ in range(40):
        try:
            st, _ = http_req(port, "GET", "/api/status", extra_headers or {})
            if st in (200, 401):
                return
        except Exception:
            pass
        time.sleep(0.1)
    raise RuntimeError(f"host on port {port} did not start")


def test_unauth_host() -> None:
    port = pick_free_port()
    tcp_port = pick_free_port()
    with tempfile.TemporaryDirectory() as fake_home:
        outside = os.path.join(fake_home, "outside")
        downloads = os.path.join(fake_home, "Downloads")
        os.makedirs(outside)
        os.makedirs(downloads)
        os.symlink(outside, os.path.join(downloads, "escape"))
        env = dict(os.environ)
        env["HOME"] = fake_home
        proc = subprocess.Popen(
            [BIN, "start", "--bind", "127.0.0.1", "--port", str(port), "--tcp-media-port", str(tcp_port), "--web-dir", WEB],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            wait_host(port)

            st, body = http_req(port, "GET", "/api/status", {"Host": f"127.0.0.1:{port}"})
            assert st == 200, f"expected 200, got {st}: {body}"

            st, body = http_req(port, "GET", "/api/status", {"Host": "evil.example.com"})
            assert st == 403, f"DNS rebinding should be 403, got {st}: {body}"

            raw = raw_http(port, b"GET /api/status HTTP/1.1\r\n\r\n")
            assert b"400" in raw[:64], f"HTTP/1.1 missing Host should be 400, got {raw[:120]!r}"

            raw = raw_http(port, f"GET /api/status HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nHost: evil.example\r\n\r\n".encode())
            assert b"400" in raw[:64], f"duplicate Host should be 400, got {raw[:120]!r}"

            raw = raw_http(port, b"GET /api/status HTTP/1.0\r\n\r\n")
            assert b"403" in raw[:64], f"HTTP/1.0 missing Host should be 403, got {raw[:120]!r}"

            st, body = http_req(
                port, "POST", "/api/clipboard",
                {"Host": f"127.0.0.1:{port}", "Origin": "https://evil.example.com", "Content-Type": "application/json"},
                b'{"text":"blocked"}',
            )
            assert st == 403, f"Cross-origin POST should be 403, got {st}: {body}"

            st, body = http_req(
                port, "GET", "/api/status",
                {"Host": f"127.0.0.1:{port}", "Sec-Fetch-Site": "cross-site"},
            )
            assert st == 403, f"Sec-Fetch-Site cross-site should be 403, got {st}: {body}"

            st, body = http_req(
                port, "POST", "/api/clipboard",
                {"Host": f"127.0.0.1:{port}", "Content-Type": "text/plain"},
                b'{"text":"csrf"}',
            )
            assert st in (403, 415), f"text/plain POST should be 403/415, got {st}: {body}"

            big_hdr = b"GET /api/status HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Pad: " + (b"A" * 70000) + b"\r\n\r\n"
            raw = raw_http(port, big_hdr)
            assert b"431" in raw[:64], f"expected 431 for huge header, got {raw[:120]!r}"

            big_body_hdr = (
                f"POST /api/offer HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
                f"Content-Type: application/json\r\nContent-Length: 2000000\r\n\r\n"
            ).encode()
            raw = raw_http(port, big_body_hdr)
            assert b"413" in raw[:64], f"expected 413 for >1MiB non-upload body, got {raw[:120]!r}"

            huge_sdp = json.dumps({"sdp": "v=0\r\n" + ("a=x:1\r\n" * 25000)}).encode()
            st, body = http_req(
                port, "POST", "/api/offer",
                {"Host": f"127.0.0.1:{port}", "Content-Type": "application/json"},
                huge_sdp,
            )
            assert st == 400, f"expected 400 for >128KiB SDP, got {st}: {body[:200]}"

            st, body = http_req(
                port, "POST", "/api/displays",
                {"Host": f"127.0.0.1:{port}", "Content-Type": "application/json"},
                b'{"width": 100000, "height": 100000, "refreshRate": 60}',
            )
            assert st == 400, f"expected 400 for 100000x100000 display, got {st}: {body}"

            st, body = http_req(
                port, "POST", "/api/files/upload",
                {
                    "Host": f"127.0.0.1:{port}",
                    "X-Destination": "downloads",
                    "X-Relative-Path": "escape/blocked.txt",
                    "X-Filename": "blocked.txt",
                },
                b"should-not-write",
            )
            assert st in (400, 403), f"symlink upload should be rejected, got {st}: {body}"
            assert not os.path.exists(os.path.join(outside, "blocked.txt")), "symlink escape wrote outside!"

            st, body = http_req(
                port, "POST", "/api/files/upload",
                {
                    "Host": f"127.0.0.1:{port}",
                    "X-Destination": "downloads",
                    "X-Relative-Path": "ok/hello.txt",
                    "X-Filename": "hello.txt",
                },
                b"hello-world",
            )
            assert st == 200, f"valid upload failed: {st}: {body}"
            assert open(os.path.join(downloads, "ok", "hello.txt"), "rb").read() == b"hello-world"

            st, body = http_req(
                port, "POST", "/api/files/upload",
                {
                    "Host": f"127.0.0.1:{port}",
                    "X-Destination": "downloads",
                    "X-Relative-Path": "sub%20dir%2Fmy%20file.txt",
                    "X-Filename": "my%20file.txt",
                },
                b"encoded-hello",
            )
            assert st == 200, f"percent-encoded upload failed: {st}: {body}"
            assert open(os.path.join(downloads, "sub dir", "my file.txt"), "rb").read() == b"encoded-hello"

            st, body = http_req(
                port, "POST", "/api/files/upload",
                {
                    "Host": f"127.0.0.1:{port}",
                    "X-Destination": "downloads",
                    "X-Relative-Path": "a%2F..%2F..%2Fescape.txt",
                    "X-Filename": "escape.txt",
                },
                b"nope",
            )
            assert st == 400, f"percent-encoded traversal should be 400, got {st}: {body}"

            st, body = http_req(
                port, "POST", "/api/files/upload",
                {
                    "Host": f"127.0.0.1:{port}",
                    "X-Destination": "downloads",
                    "X-Entry-Type": "directory",
                    "X-Relative-Path": "dirs%2Fempty%20sub",
                    "X-Filename": "empty%20sub",
                },
                b"",
            )
            assert st == 200, f"directory upload failed: {st}: {body}"
            assert os.path.isdir(os.path.join(downloads, "dirs", "empty sub")), "directory upload did not create dir"

            raw_index = raw_http(port, f"GET / HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n".encode())
            assert b"Content-Security-Policy:" in raw_index, f"missing CSP header on /: {raw_index[:400]!r}"

            prebody_csrf = (
                f"POST /api/files/upload HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
                f"Origin: https://evil.example.com\r\nContent-Type: text/plain\r\n"
                f"Content-Length: 67108864\r\n\r\n"
            ).encode()
            raw = raw_http(port, prebody_csrf)
            assert b"403" in raw[:64], f"expected instant pre-body 403, got {raw[:120]!r}"

            print("PASS: unauth host security checks (19/19)")
        finally:
            proc.terminate()
            try:
                proc.communicate(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.communicate()


def test_token_primary_host() -> None:
    port = pick_free_port()
    tok = "testtok1234567890abcdef"
    with tempfile.TemporaryDirectory() as td:
        link_file = os.path.join(td, "link.json")
        proc = subprocess.Popen(
            [BIN, "start", "--bind", "127.0.0.1", "--port", str(port), "--token", tok, "--link-file", link_file, "--web-dir", WEB],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            wait_host(port)
            st, body = http_req(port, "GET", "/api/status", {"Host": f"127.0.0.1:{port}"})
            assert st == 401, f"primary --token without auth should be 401, got {st}: {body}"

            st, body = http_req(
                port, "GET", "/api/status",
                {"Host": f"127.0.0.1:{port}", "Cookie": f"tr_direct={tok}"},
            )
            assert st == 200, f"primary --token with cookie auth should be 200, got {st}: {body}"

            st, body = http_req(
                port, "POST", "/api/auth",
                {"Host": f"127.0.0.1:{port}", "Content-Type": "application/json"},
                json.dumps({"token": tok}).encode(),
            )
            assert st == 200, f"POST /api/auth should be 200, got {st}: {body}"

            # 5 consecutive bad passcode attempts -> 6th returns 429 RATE_LIMITED
            for attempt in range(5):
                st, body = http_req(
                    port, "POST", "/api/auth",
                    {"Host": f"127.0.0.1:{port}", "Content-Type": "application/json"},
                    json.dumps({"token": f"wrong-{attempt}"}).encode(),
                )
                assert st == 401, f"bad auth #{attempt + 1} expected 401, got {st}: {body}"
            st, body = http_req(
                port, "POST", "/api/auth",
                {"Host": f"127.0.0.1:{port}", "Content-Type": "application/json"},
                json.dumps({"token": tok}).encode(),
            )
            assert st == 429 and b"RATE_LIMITED" in body, f"6th auth attempt expected 429 RATE_LIMITED, got {st}: {body}"

            mode = os.stat(link_file).st_mode & 0o777
            assert mode == 0o600, f"link_file mode expected 0600, got {oct(mode)}"

            print("PASS: primary --token auth + rate-limit + 0600 link-file checks (5/5)")
        finally:
            proc.terminate()
            try:
                out, err = proc.communicate(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                out, err = proc.communicate()
            assert tok not in out, f"token leaked to stdout! {out}"
            assert tok not in err, f"token leaked to stderr! {err}"
            print("PASS: token redacted from stdout/stderr")


def main() -> int:
    if not os.path.isfile(BIN):
        print(f"ERROR: missing binary {BIN}; run ./build-app.sh first", file=sys.stderr)
        return 2
    test_unauth_host()
    test_token_primary_host()
    bad_tok = subprocess.run(
        [BIN, "start", "--bind", "127.0.0.1", "--port", str(pick_free_port()), "--token", "bad;Secure", "--web-dir", WEB],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=5,
    )
    assert bad_tok.returncode != 0, "unsafe cookie token should be rejected at startup"
    print("PASS: unsafe --token rejected at startup")
    print("PASS: headless security E2E suite (25/25)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
