# PicoFrame

**Ultra-fast, ~0.55 MB native macOS remote desktop host + `WKWebView` viewer written in [Blood](https://blood-lang.org) (`0.0.23`).**

PicoFrame streams **120 fps hardware HEVC/H.264** video and **hardware Opus** audio directly to any modern browser or its built-in native macOS viewer over **P2P WebRTC** (UDP + ICE-TCP fallback across LAN, WireGuard, Tailscale, Headscale, ZeroTier, NetBird, or SSH/tunnel relays) with **zero third-party dynamic libraries**—no Electron, no `libwebrtc`, no MbedTLS, and no cloud account.

---

## PicoFrame vs Remote Desktop Products

| Feature | PicoFrame (Blood) | TailRemote (Swift + C + MbedTLS) | Moonlight + Sunshine | RustDesk | Parsec | TeamViewer | Apple Screen Sharing (VNC) |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Stripped / installed host size** | **790.9 KiB** binary (host + native viewer) / **565.6 KiB** `.tar.gz` `.app` bundle | 1.47 MiB binary / 0.50 MB `.dmg` | 10–43 MB | 26–89 MB | 50–120 MB | 65–200 MB | Built-in |
| **Third-party runtime / TLS / WebRTC deps** | **0 — Apple Frameworks only** | MbedTLS + Swift runtime | FFmpeg + Boost + OpenSSL + libs | Rust runtime + third-party libs | Proprietary | Electron / Qt + proprietary libs | Built-in (Apple VNC) |
| **Browser viewer (no client app)** | **Yes** | Yes | No (native client / external bridge) | Limited (web client via server) | No (desktop/mobile client) | Limited (browser client on paid plans) | No (VNC client app) |
| **120 fps hardware HEVC / H.264** | **Yes** (`ScreenCaptureKit` + `VideoToolbox`) | Yes | Yes | Partial (codec/FPS varies) | Yes | No (capped lower) | No |
| **Hardware Opus audio** | **Yes** (`AudioToolbox`) | Yes | Yes | Yes (software Opus) | Yes | Proprietary | No |
| **Single-cursor 60 Hz shape sync** | **Yes** (no cursor duplication) | Yes | Host cursor mode dependent | Partial | Yes | Partial | Partial (VNC cursor) |
| **Virtual HiDPI display + Auto-Fit resize** | **Yes** (dynamic in-place `CGVirtualDisplay` auto-fit) | Yes (manual) | Partial (Apollo / external driver) | No | Virtual display (paid) | No | Yes (High Performance) |
| **View-Only, Lock-on-Exit, local screenshot/recording** | **Yes** (zero host load recording + BG FPS power save) | No | Partial | Yes | Partial | Yes | Partial |
| **Bidirectional clipboard (2 MiB text + 4 MiB PNG)** | **Yes** | Text only | No | Yes | Text only | Yes | Yes |
| **Network agnostic (LAN + mDNS + overlay)** | **Yes** (Direct LAN + mDNS + Tailscale / WireGuard / NetBird / ZeroTier) | Yes | LAN / port-forward / VPN | Relay / direct IP | Proprietary STUN/TURN | Proprietary relay | LAN / Back to My Mac / VPN |
| **Cloud account / relay required** | **No** | No | No | Optional (self-hostable relay) | Yes | Yes | No (Apple ID optional) |

---

## PicoFrame (Blood) vs Original Swift/C Host

| Metric / Subsystem | PicoFrame (Blood `0.0.23`) | Original TailRemote (Swift + C + MbedTLS) | Delta |
| :--- | :--- | :--- | :--- |
| **Stripped `arm64` binary** | **790.9 KiB** (host + native `WKWebView` viewer) | 1.47 MiB | **-48%** |
| **Complete `.app` archive** | **565.6 KiB** (`.tar.gz`) | 0.50 MB (`.dmg`) | Self-contained host + native viewer |
| **DTLS 1.2** | Pure Blood AES-128-GCM + Apple `SecKey` P-256 (`dtls_p256.c`, client cert verification) | Bundled MbedTLS | Zero external crypto library |
| **HTTP/1.1 server** | Pure Blood `std.sys.Poll` (`kqueue`) dual-listener | Swift NIO / BSD sockets wrapper | Zero third-party HTTP deps |
| **Automated test suite** | **255 workspace tests** + **16 live headless security E2E checks** + **headless auto-reconnect & `SIGTERM` E2E** (RFC 3711 SRTP, NIST AES-128-GCM, DTLS 1.2, TWCC/BWE, RTP pacer, impaired-network 5% loss + 180 ms RTT NACK, live `AudioToolbox` Opus, system actions & `lockOnDisconnect`) | XCTest suite | Full protocol + security + headless E2E coverage |

---

## Performance & Resource Benchmarks

### Live PicoFrame Host Benchmarks (Calm Hosts)

Measured live against `PicoFrame.app` (`--release --opt z --lto full`) on calm Apple Silicon hosts with full load disclosure (`1728×1116` ProMotion 120 Hz continuous CoreAnimation motion, reusable zero-alloc poll buffers, RTP burst pacing, TWCC/OWD BWE, Opus silence DTX, and `2 ms` `kqueue` media tick):

1. **Cross-Machine Wi-Fi LAN — Chrome Viewer (`Apple M2 Pro` 12-core host, load `2.3–2.8` → `Apple M1 Pro` 10-core viewer, load `2.1–2.4`)** — 10 s steady-state `RTCPeerConnection.getStats()` at `60 fps` and `120 fps` targets + 48 kHz stereo Opus audio.
2. **Same-Machine Loopback — Chrome Viewer (`Apple M2 Pro` 12-core, load `1.9–2.6`)** — 10 s steady-state `RTCPeerConnection.getStats()` at `60 fps` and `120 fps` targets + HTTP/1.1 Keep-Alive throughput (`1,500` requests).
3. **Same-Machine Loopback — Native `WKWebView` Viewer (`Apple M2 Pro` 12-core, load `2.2–2.7`)** — 10 s steady-state `60 fps` and `120 fps` targets via `picoframe view --headless`.

| Workload / Metric | Cross-Machine LAN Chrome (`M2 Pro` → `M1 Pro`, load `2.1–2.8`) | Loopback Chrome (`M2 Pro`, load `1.9–2.6`) | Loopback Native `WKWebView` (`M2 Pro`, load `2.2–2.7`) | Notes |
| :--- | ---: | ---: | ---: | :--- |
| **Live Stream FPS (`60 fps` target)** | **60.1 fps** (`11.5%` host CPU) | **60.0 fps** (`7.8%` host CPU) | **60.0 fps** (`12.4%` host CPU) | Exact 60.0 fps lock, zero drops |
| **Live Stream FPS (`120 fps` target)** | **119.7 fps** (`16.3–19.5%` host CPU) | **119.9 fps** (`10.2%` host CPU) | **119.5 fps** (`20.6%` host CPU) | Hardware `VideoToolbox` on 120 Hz ProMotion |
| **BWE Target / Encoder Cap** | **25.8–30.0 Mbps** | **30.0 Mbps / 29.1–30.0 Mbps** | **30.0 Mbps / 30.0 Mbps** | TWCC + OWD delay-BWE + `2.5×` RTP pacing |
| **Frame Drops** | **0 drops** (`0 / 1,203` @ 120 fps) | **0 drops** (`0 / 1,203` @ 120 fps) | **0 drops** | Adaptive `jitterBufferTarget` + hardware decode |
| **Freezes (`freezeCount` / duration)** | **0 freezes (`0.000 s`)** | **0 freezes (`0.000 s`)** | **0 freezes (`0.000 s`)** | 30 s GOP + `PrioritizeEncodingSpeedOverQuality` |
| **WebRTC RTT** | **9–23 ms** (avg `12.5–14.9 ms`) | **1–3 ms** (avg `1.8–2.3 ms`) | **1–3 ms** | Direct UDP (`SO_SNDBUF`/`SO_RCVBUF` 1 MiB) |
| **Video Jitter Buffer / Decode** | **7.7–7.9 ms** / **2.66–2.96 ms** | **0.79–1.98 ms** / **1.74–2.05 ms** | — | Hardware `VideoToolbox` decode |
| **Audio Jitter Buffer / Loss / Idle DTX** | **20–23 ms** / **0% loss** (`1.0 pkt/s` DTX) | **15–29 ms** / **0% loss** (`1.0 pkt/s` DTX) | **1.0 pkt/s** DTX | 48 kHz stereo `AudioToolbox` Opus, `-98%` idle pkts |
| **Video Packet Loss / NACK / PLI** | **0%** (`0` lost, `0` NACK, `0` PLI) | **0%** (`0` lost, `0` NACK, `0` PLI) | **0%** | 2048-slot NACK/RTX retransmission ring |
| **Host Process RAM (RSS) / Idle CPU** | **63.9 MiB** (`0.7%` idle CPU) | **63.5 MiB** (`0.7%` idle CPU) | **67.3 MiB** | Reusable zero-alloc poll buffers (0 leaks in 45–210 min runs) |
| **Graceful Session Cleanup (`SIGTERM`)** | — | — | **0.01–0.10 s** | Synchronous `DELETE /api/sessions/<id>`, 0 zombies |
| **HTTP/1.1 Keep-Alive API** | — | **14,014 req/s (`0.07 ms/req`)** | — | Pure Blood `std.sys.Poll` (`kqueue`) |
| **Impaired Network E2E (5% loss, 180 ms RTT, reordering)** | — | **100% NACK recovery, 0% audio ROC error** | — | BWE → VideoToolbox 10% hysteresis throttling |

### Reference Engine & Competitor Baselines

Reference numbers from the upstream [`LewisOrton/tailremote`](https://github.com/LewisOrton/tailremote) benchmark (Apple M3 Pro, Release, black-box `libwebrtc M158` receiver through a seeded UDP impairment proxy):

| Workload / Metric | Google `libwebrtc M158` | `TailRTC` (C11 + MbedTLS) | PicoFrame (Blood, zero-MbedTLS) |
| :--- | ---: | ---: | ---: |
| **4K60 / 60 fps Clean LAN** | 59.6 fps (11 drops), full p99 151.2 ms, CPU 52.2% | 60.0 fps (0 drops), full p99 23.9 ms, CPU 45.3% | **60.1 fps** (`0` drops, `0` freezes), **7.8–11.5% host CPU** (calm live desktop) |
| **1440p120 / 120 fps Clean LAN** | 117.5 fps (20 drops), steady p99 87.3 ms | 120.3 fps (0 drops), steady p99 11.7 ms | **119.7 fps** LAN / **119.9 fps** loopback (`0` drops), **10.2–19.5% host CPU** |
| **Impaired Network (3–5% loss + 80–180 ms RTT)** | 4.8 fps (stalled, 1.7 Mbps) | 39.6 fps (12.5 Mbps, 0 queue drops) | **100% NACK recovery** (2048-slot RTX) + TWCC/OWD BWE + RTP pacing |
| **Binary Footprint (macOS arm64)** | 12.1 MiB (`WebRTC.framework`) | 1.47 MiB stripped / 0.50 MB `.dmg` | **790.9 KiB** stripped (**-48%**) / **565.6 KiB** `.tar.gz` |

---

## Quick Start

### Prerequisites

- macOS 14.0+ (Apple Silicon or Intel)
- Xcode Command Line Tools (`clang`, `strip`, `codesign`)
- [Blood](https://blood-lang.org) toolchain (`0.0.23`)
- Python 3 (optional, used by `scripts/minify-web.py` during `.app` packaging)

### Build, Test & Package

```sh
# Run all 255 workspace unit and integration tests (local-only, no cloud CI)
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
