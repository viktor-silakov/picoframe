# PicoFrame

**Ultra-fast, ~0.46 MB native macOS remote desktop host written in [Blood](https://blood-lang.org) (`0.0.23`).**

PicoFrame streams **120 fps hardware HEVC/H.264** video and **hardware Opus** audio directly to any modern browser over **P2P WebRTC** (LAN, WireGuard, Tailscale, Headscale, ZeroTier, NetBird) with **zero third-party dynamic libraries**—no Electron, no `libwebrtc`, no MbedTLS, and no cloud account.

---

## PicoFrame vs Remote Desktop Products

| Feature | PicoFrame (Blood) | TailRemote (Swift + C + MbedTLS) | Moonlight + Sunshine | RustDesk | Parsec | TeamViewer | Apple Screen Sharing (VNC) |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Stripped / installed host size** | **636 KiB** binary / **467 KiB** `.tar.gz` `.app` bundle | 1.47 MiB binary / 0.50 MB `.dmg` | 10–43 MB | 26–89 MB | 50–120 MB | 65–200 MB | Built-in |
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
| **Stripped `arm64` binary** | **636 KiB** | 1.47 MiB | **-57%** |
| **Complete `.app` archive** | **467 KiB** (`.tar.gz`) | 0.50 MB (`.dmg`) | Smaller self-contained bundle |
| **DTLS 1.2** | Pure Blood AES-128-GCM + 146-line Apple `SecKey` P-256 (`dtls_p256.c`) | Bundled MbedTLS | Zero external crypto library |
| **HTTP/1.1 server** | Pure Blood `std.sys.Poll` (`kqueue`) dual-listener | Swift NIO / BSD sockets wrapper | Zero third-party HTTP deps |
| **Automated test suite** | **181 automated tests** (RFC 3711 SRTP, NIST AES-128-GCM, DTLS 1.2, interleaved video+audio ROC rollover, live `AudioToolbox` Opus) | XCTest suite | Full protocol + live audio coverage |

---

## Quick Start

### Prerequisites

- macOS 14.0+ (Apple Silicon or Intel)
- Xcode Command Line Tools (`clang`, `strip`, `codesign`)
- [Blood](https://blood-lang.org) toolchain (`0.0.23`)
- Python 3 (optional, used by `scripts/minify-web.py` during `.app` packaging)

### Build, Test & Package

```sh
# Run all 181 workspace unit and integration tests
blood test

# Build, strip, minify web assets, and ad-hoc sign the .app bundle + .tar.gz archive
./build-app.sh
```

### Run & Manage the Host

Before streaming, grant **Screen Recording** and **Accessibility** permissions in **System Settings → Privacy & Security**.

```sh
# Start directly on LAN / WireGuard / any interface
picoframe start --direct

# Start bound to Tailscale / overlay networking
picoframe start --tailscale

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
