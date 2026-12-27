# PicoFrame

**Ultra-fast, ~0.53 MB native macOS remote desktop host + `WKWebView` viewer written in [Blood](https://blood-lang.org) (`0.0.23`).**

PicoFrame streams **120 fps hardware HEVC/H.264** video and **hardware Opus** audio directly to any modern browser or its built-in native macOS viewer over **P2P WebRTC** (UDP + ICE-TCP fallback across LAN, WireGuard, Tailscale, Headscale, ZeroTier, NetBird, or SSH/tunnel relays) with **zero third-party dynamic libraries**—no Electron, no `libwebrtc`, no MbedTLS, and no cloud account.

---

## PicoFrame vs Remote Desktop Products

| Feature | PicoFrame (Blood) | TailRemote (Swift + C + MbedTLS) | Moonlight + Sunshine | RustDesk | Parsec | TeamViewer | Apple Screen Sharing (VNC) |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Stripped / installed host size** | **772.5 KiB** binary (host + native viewer) / **546.5 KiB** `.tar.gz` `.app` bundle | 1.47 MiB binary / 0.50 MB `.dmg` | 10–43 MB | 26–89 MB | 50–120 MB | 65–200 MB | Built-in |
| **Third-party runtime / TLS / WebRTC deps** | **0 — Apple Frameworks only** | MbedTLS + Swift runtime | FFmpeg + Boost + OpenSSL + libs | Rust runtime + third-party libs | Proprietary | Electron / Qt + proprietary libs | Built-in (Apple VNC) |
| **Browser viewer (no client app)** | **Yes** | Yes | No (native client / external bridge) | Limited (web client via server) | No (desktop/mobile client) | Limited (browser client on paid plans) | No (VNC client app) |
| **120 fps hardware HEVC / H.264** | **Yes** (`ScreenCaptureKit` + `VideoToolbox`) | Yes | Yes | Partial (codec/FPS varies) | Yes | No (capped lower) | No |
| **Hardware Opus audio** | **Yes** (`AudioToolbox`) | Yes | Yes | Yes (software Opus) | Yes | Proprietary | No |
| **Single-cursor 60 Hz shape sync** | **Yes** (no cursor duplication) | Yes | Host cursor mode dependent | Partial | Yes | Partial | Partial (VNC cursor) |
| **Virtual HiDPI display + mode switching** | **Yes** | Yes | Partial (via external virtual display driver) | No | Virtual display (paid) | No | Partial (single resolution) |
| **Network agnostic (LAN + mDNS + overlay)** | **Yes** (Direct LAN + mDNS + Tailscale / WireGuard / NetBird / ZeroTier) | Yes | LAN / port-forward / VPN | Relay / direct IP | Proprietary STUN/TURN | Proprietary relay | LAN / Back to My Mac / VPN |
| **Cloud account / relay required** | **No** | No | No | Optional (self-hostable relay) | Yes | Yes | No (Apple ID optional) |

---

## PicoFrame (Blood) vs Original Swift/C Host

| Metric / Subsystem | PicoFrame (Blood `0.0.23`) | Original TailRemote (Swift + C + MbedTLS) | Delta |
| :--- | :--- | :--- | :--- |
| **Stripped `arm64` binary** | **772.5 KiB** (host + native `WKWebView` viewer) | 1.47 MiB | **-49%** |
| **Complete `.app` archive** | **546.5 KiB** (`.tar.gz`) | 0.50 MB (`.dmg`) | Self-contained host + native viewer |
| **DTLS 1.2** | Pure Blood AES-128-GCM + Apple `SecKey` P-256 (`dtls_p256.c`, client cert verification) | Bundled MbedTLS | Zero external crypto library |
| **HTTP/1.1 server** | Pure Blood `std.sys.Poll` (`kqueue`) dual-listener | Swift NIO / BSD sockets wrapper | Zero third-party HTTP deps |
| **Automated test suite** | **248 workspace tests** + **16 live headless security E2E checks** + **headless auto-reconnect & `SIGTERM` E2E** (RFC 3711 SRTP, NIST AES-128-GCM, DTLS 1.2, TWCC/BWE, RTP pacer, impaired-network 5% loss + 180 ms RTT NACK, live `AudioToolbox` Opus) | XCTest suite | Full protocol + security + headless E2E coverage |

---

## Performance & Resource Benchmarks

### Live PicoFrame Host Benchmarks

Measured live against `PicoFrame.app` (`--release --opt z --lto full`), including explicit host load disclosure:

1. **Cross-Machine LAN — Native `WKWebView` Viewer (Apple M1 Pro 10-core host, load `1.9–2.0`, 120 Hz ProMotion `1728×1116` → separate Mac)** — sustained 120 Hz CoreAnimation motion with reusable zero-alloc poll buffers, RTP burst pacing, and TWCC delay-BWE (`60 fps` and `120 fps` targets, 30 Mbps cap).
2. **Cross-Machine Wi-Fi / LAN — Chrome Viewer (Apple M1 Pro 10-core host, load `5.4–6.5`)** — continuous 120 Hz `1728×1116` motion + 48 kHz stereo Opus audio for 10 s (`RTCPeerConnection.getStats()`).
3. **Same-Machine Loopback (Apple M5 10-core host, heavy background load `15.0–26.4`)** — desktop `1512×982` + audio (`kqueue` media tick tuned from `8 ms` → `2 ms`).

| Workload / Metric | Cross-Machine LAN Native (`M1 Pro`, load `1.9–2.0`) | Cross-Machine LAN Chrome (`M1 Pro`, load `5.4–6.5`) | Loopback (`M5`, load `15–26`, 8 ms → 2 ms tick) | Notes |
| :--- | ---: | ---: | ---: | :--- |
| **Live Stream FPS (`60 fps` target)** | **56.7 fps** (`6.1%` host CPU) | — | 46–59 → **59–67 fps** | 2.2× lower host CPU after zero-alloc poll buffers |
| **Live Stream FPS (`120 fps` target)** | **108.6 fps** (`13.5%` host CPU) | **96–102 fps** (`22.2%` CPU) | — | Hardware `VideoToolbox` H.264/HEVC on ProMotion |
| **BWE Target / Encoder Cap** | **30.0 Mbps / 30.0 Mbps** | — | — | TWCC + OWD delay-BWE + `2.5×` RTP burst pacing |
| **Frame Drops** | **0 drops** | **0 drops** (`0 / 1,251` frames) | **0 drops** (steady-state) | Hardware `VideoToolbox` + `DataRateLimits` |
| **Freezes (`freezeCount` / duration)** | **0 freezes** | **0 freezes (`0.000 s`)** | **0 freezes (`0.000 s`)** | 60 s GOP + `PrioritizeEncodingSpeedOverQuality` |
| **WebRTC RTT** | **4–6 ms** (LAN) | **6–14 ms** (Wi-Fi/LAN) | 7–10 ms → **1–3 ms (-85%)** | Direct UDP (`SO_SNDBUF`/`SO_RCVBUF` 1 MiB) |
| **Video Jitter Buffer / Decode** | — | **0.83–0.90 ms** / **1.49 ms** | **1.32 ms** / **1.14 ms** | Sub-millisecond LAN jitter buffer |
| **Audio Jitter Buffer / Loss** | — | **62.1 ms** / **0% loss** (`641` pkts) | 158–275 ms / **0% loss** | 48 kHz stereo `AudioToolbox` Opus, per-SSRC SRTP |
| **Video Packet Loss** | **0%** | **0%** (`0` lost) | **0%** (`0` lost) | 2048-slot NACK/RTX retransmission ring |
| **Host Process RAM (RSS)** | **43–48 MiB** | **38.3 MiB** | **46.4 MiB** | Zero-alloc reusable video/audio/UDP poll buffers |
| **Graceful Session Cleanup (`SIGTERM`)** | **0.10 s** (remote tunnel) | — | **0.01 s** (local E2E) | Synchronous `DELETE /api/sessions/<id>`, 0 zombies |
| **HTTP/1.1 Keep-Alive API** | — | — | **1,363 req/s (`0.73 ms/req`)** | Pure Blood `std.sys.Poll` (`kqueue`) |
| **Impaired Network E2E (5% loss, 180 ms RTT, reordering)** | — | — | **100% NACK recovery, 0% audio ROC error** | BWE → VideoToolbox 10% hysteresis throttling |

### Reference Engine & Competitor Baselines

Reference numbers from the upstream [`LewisOrton/tailremote`](https://github.com/LewisOrton/tailremote) benchmark (Apple M3 Pro, Release, black-box `libwebrtc M158` receiver through a seeded UDP impairment proxy):

| Workload / Metric | Google `libwebrtc M158` | `TailRTC` (C11 + MbedTLS) | PicoFrame (Blood, zero-MbedTLS) |
| :--- | ---: | ---: | ---: |
| **4K60 HEVC Clean LAN** | 59.6 fps (11 drops), full p99 151.2 ms, CPU 52.2% | 60.0 fps (0 drops), full p99 23.9 ms, CPU 45.3% | Hardware `VideoToolbox` HEVC/H.264, **6.1% host CPU** (live 60 fps desktop) |
| **1440p120 HEVC Clean LAN** | 117.5 fps (20 drops), steady p99 87.3 ms | 120.3 fps (0 drops), steady p99 11.7 ms | **108.6 fps** @ **13.5% CPU** (live LAN), **1–3 ms** loopback RTT |
| **Impaired Network (3–5% loss + 80–180 ms RTT)** | 4.8 fps (stalled, 1.7 Mbps) | 39.6 fps (12.5 Mbps, 0 queue drops) | **100% NACK recovery** (2048-slot RTX) + TWCC/OWD BWE + RTP pacing |
| **Binary Footprint (macOS arm64)** | 12.1 MiB (`WebRTC.framework`) | 1.47 MiB stripped / 0.50 MB `.dmg` | **772.5 KiB** stripped (**-49%**) / **546.5 KiB** `.tar.gz` |

---

## Quick Start

### Prerequisites

- macOS 14.0+ (Apple Silicon or Intel)
- Xcode Command Line Tools (`clang`, `strip`, `codesign`)
- [Blood](https://blood-lang.org) toolchain (`0.0.23`)
- Python 3 (optional, used by `scripts/minify-web.py` during `.app` packaging)

### Build, Test & Package

```sh
# Run all 248 workspace unit and integration tests (local-only, no cloud CI)
blood check && blood test

# Build, strip, minify web assets, and ad-hoc sign the .app bundle + .tar.gz archive
./build-app.sh

# Run headless local security and auto-reconnect/SIGTERM E2E suites
python3 scripts/e2e-security.py
python3 scripts/e2e-reconnect.py
```

### Run & Manage the Host

Before streaming, grant **Screen Recording** and **Accessibility** permissions in **System Settings → Privacy & Security**.

```sh
# Start directly on LAN / WireGuard / any interface
picoframe start --direct

# Start bound to Tailscale / overlay networking
picoframe start --tailscale

# Open the built-in native WKWebView viewer (use --headless for automated tests)
picoframe view http://127.0.0.1:17581 --title "Remote Mac"

# Install or remove the per-user LaunchAgent background service
picoframe install-service
picoframe uninstall-service

# Inspect host status, listener URLs, and macOS permissions
picoframe status

# List connected/virtual displays and permission state
picoframe displays

# Print a UTF-8 QR code in the terminal for mobile/tablet pairing
picoframe qr <url>

# Send a Wake-on-LAN magic packet
picoframe wake <mac>
```

---

## Architecture

PicoFrame is organized into **22 Blood packages** in `workspace.blood` plus a zero-dependency browser viewer in `web/`:

- **WebRTC Stack (`rtc_*`, 9 packages)**:
  - `rtc_engine` — peer connection state machine and media/data orchestration
  - `rtc_types` — shared WebRTC primitives and packet buffers
  - `rtc_sdp` — SDP offer/answer parsing and generation
  - `rtc_ice` — ICE-Lite candidate handling and STUN connectivity checks
  - `rtc_dtls` — pure Blood DTLS 1.2 + AES-128-GCM paired with 146-line Apple `SecKey` P-256 (`dtls_p256.c`)
  - `rtc_srtp` — RFC 3711 SRTP/SRTCP encryption, authentication, and ROC rollover
  - `rtc_rtp` — RTP packetization for HEVC/H.264 video and Opus audio
  - `rtc_bwe` — bandwidth estimation and adaptive bitrate feedback
  - `rtc_sctp` — SCTP over DTLS and WebRTC DataChannels (input, cursor, clipboard, file transfer)
- **Host, Networking & macOS Integration (`tr_*`, 9 packages)**:
  - `tr_macos` — Objective-C/C FFI bridge (`macos_bridge.m`) linking only Apple system frameworks (`ScreenCaptureKit`, `VideoToolbox`, `AudioToolbox`, `CoreMedia`, `CoreVideo`, `CoreGraphics`, `ApplicationServices`, `IOKit`, `AppKit`, `Foundation`, `Security`, `CoreFoundation`)
  - `tr_http_server` — pure Blood `std.sys.Poll` (`kqueue`) dual-listener HTTP/1.1 & signaling server
  - `tr_tailhttp` — RFC 9112 HTTP/1.1 parser and serializer
  - `tr_json` — JSON parser and serializer for signaling and API payloads
  - `tr_settings` — host configuration persistence
  - `tr_transfer` — chunked file and clipboard transfer over DataChannel/HTTP
  - `tr_tailscale` — Tailscale / overlay interface discovery and routing helpers
  - `tr_mdns` — mDNS / Bonjour LAN service advertisement
  - `tr_wol` — Wake-on-LAN magic packet sender
- **Shared Utilities (`shared_*`, 3 packages)**:
  - `shared_clock` — monotonic and NTP/RTP wall-clock helpers
  - `shared_pacer` — frame and packet pacing
  - `shared_qr` — UTF-8 terminal QR code generator
- **CLI & Host Entrypoint (`picoframe_host` / `pkg/tailremote_host`)**:
  - CLI command dispatch (`start`, `status`, `url`, `displays`, `qr`, `wake`, `install-service`, `uninstall-service`), LaunchAgent management, and dual-listener server startup.
- **Browser Viewer (`web/`)**:
  - Self-contained HTML/CSS/JS WebRTC client featuring WebCodecs/MediaStream playback, 60 Hz cursor shape sync, touch & soft-keyboard input, HiDPI display switcher, zoom/pan, clipboard sync, file transfer queue, and multi-language i18n.

---

## License & Attribution

PicoFrame is licensed under the **GNU Affero General Public License v3.0 (`AGPL-3.0`)** — see [`LICENSE`](LICENSE).

PicoFrame is a ground-up **Blood** rewrite for macOS incorporating the `AGPL-3.0` web viewer and wire protocol concepts from **TailRemote**.
