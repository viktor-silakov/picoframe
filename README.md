<div align="center">

![PicoFrame — 462 KiB native macOS remote desktop](assets/hero-banner.png)

# PicoFrame

**A 462 KiB native macOS remote desktop — host and viewer in one binary.**

120 fps hardware HEVC/H.264 + hardware Opus over P2P WebRTC.
**Zero third-party libraries.** No Electron. No `libwebrtc`. No MbedTLS. No cloud account.

[![macOS 14+](https://img.shields.io/badge/macOS-14.0%2B%20Apple%20Silicon-000000?logo=apple&logoColor=white)](#install)
[![Bundle Size](https://img.shields.io/badge/bundle-462%20KiB%20.tar.xz-10b981)](#performance--resource-benchmarks)
[![Dependencies](https://img.shields.io/badge/third--party%20libs-0-2563eb)](#architecture)
[![Tests](https://img.shields.io/badge/tests-267%20unit%20%2B%2049%20E2E-8b5cf6)](#build-from-source)
[![License: AGPL-3.0](https://img.shields.io/badge/license-AGPL--3.0-f59e0b)](LICENSE)

[Features](#what-makes-picoframe-different) · [Install](#install) · [Benchmarks](#performance--resource-benchmarks) · [Comparison](#how-picoframe-compares) · [Architecture](#architecture) · [Security](SECURITY.md)

</div>

---

**PicoFrame** is a remote desktop for the Mac. The whole download is **462 KiB** and holds **both the WebRTC host and a native macOS viewer** in one **855.0 KiB** `arm64` binary. It is written in [Blood](https://blood-lang.org) (`0.0.23`) with an Objective-C bridge to Apple system frameworks, and it needs no account and no relay. Connect from any browser or from the built-in native window over LAN, Tailscale, WireGuard, ZeroTier, NetBird, or SSH/tunnel forwards.

It fits on a 3.5-inch floppy disk three times, in case two copies go bad.

PicoFrame started as a port of [TailRemote](https://github.com/LewisOrton/tailremote). See [what comes from it](#license--attribution).

```sh
curl -fsSL https://raw.githubusercontent.com/viktor-silakov/picoframe/main/install.sh | bash
```

https://github.com/user-attachments/assets/c8d797d8-d5b0-406f-8ee7-09f52c6f7fb9

---

## What Makes PicoFrame Different

![PicoFrame native macOS viewer and live WebRTC telemetry panel](assets/ui-showcase.png)

- **One 462 KiB Bundle = Host + Native Viewer**
  Connect from Chrome/Safari/Firefox or launch `picoframe view <url>` for a dedicated native macOS window with titlebar quick controls, Dock badge, live session subtitle/tooltip, and a `--headless` mode for automated testing.
- **Crash-Proof macOS Privacy Curtain**
  Black out the host Mac's physical screen while you work remotely (`ScreenCaptureKit` `excludingWindows` keeps the remote stream crystal clear). If the viewer disconnects, the host crashes, or someone presses the local escape shortcut, the curtain exits automatically.
  Turn it on with one click from the toolbar. The optional **glass** look shows a heavily blurred live picture instead of black. It hides text, not the fact that something is happening, so keep the default black for secrets.
- **0–150% Audio Boost + CoreAudio Host Mute**
  Stream 48 kHz stereo hardware Opus with up to 150% client gain boost and a one-click **Mute Host** toggle that silences the remote Mac's speakers while sending full audio to you. Opus silence DTX cuts idle audio packets by 98%.
- **Zero-Stutter Live Adaptation**
  Non-blocking `~10 ms` live FPS updates (`5 / 30 / 60 / 90 / 120 fps`), automatic background/occluded power save, TWCC/OWD delay-based BWE, and **client-side adaptive CPU backoff** that steps FPS down cleanly if your local Mac is busy—while explicitly labeling `drop N (local)` vs `(net)` in telemetry so you never chase phantom network bugs.

  ![Switching a live session from 30 to 120 fps, shown by the built-in Stats HUD](assets/picoframe-fps-loop.gif)

- **Built for Daily macOS Work**
  - Dynamic in-place **Virtual HiDPI Display (`CGVirtualDisplay`)** with 1:1 Auto-Fit window resize
  - **Bidirectional clipboard** (2 MiB text + 4 MiB PNG) with instant synchronous `Cmd+V` capture for **voice dictation**
  - **Keyboard & mouse fidelity**: `CapsLock` layout switching, Cyrillic/non-Latin `Cmd+C/V/X/A/Z`, double/triple-click `clickState`, side mouse buttons, 60 Hz single-cursor shape sync, and live modifier sync on mouse events
  - **View-Only**, **Lock-on-Exit**, **zero-host-load local screenshot/recording**, drag-and-drop file transfer, mDNS discovery, terminal UTF-8 QR pairing, and Wake-on-LAN
- **100% Local & Offline-First**
  Zero cloud accounts, zero telemetry, zero external CDN requests (even all 9 UI languages are served locally from the host).

![Crash-proof macOS Privacy Curtain via ScreenCaptureKit excludingWindows](assets/privacy-curtain.png)

---

## Install

### Prerequisites

- **macOS 14.0+** (Apple Silicon `arm64`)
- Grant **Screen Recording** and **Accessibility** in **System Settings → Privacy & Security** on the host Mac.

### Install or Update

```sh
curl -fsSL https://raw.githubusercontent.com/viktor-silakov/picoframe/main/install.sh | bash
```

[`install.sh`](install.sh) downloads the latest release, verifies its SHA-256 checksum, puts `PicoFrame.app` in `/Applications` and links the `picoframe` command. It does not use `sudo`. Run it again to update.

```sh
# Install a specific version
curl -fsSL https://raw.githubusercontent.com/viktor-silakov/picoframe/main/install.sh | PICOFRAME_VERSION=v0.1.7 bash

# Uninstall
curl -fsSL https://raw.githubusercontent.com/viktor-silakov/picoframe/main/install.sh | bash -s -- --uninstall
```

<details>
<summary>Manual install</summary>

```sh
curl -fLO https://github.com/viktor-silakov/picoframe/releases/latest/download/PicoFrame-macos-arm64.tar.xz
curl -fLO https://github.com/viktor-silakov/picoframe/releases/latest/download/SHA256SUMS.txt
shasum -a 256 -c SHA256SUMS.txt
tar -xf PicoFrame-macos-arm64.tar.xz -C /Applications
ln -sf /Applications/PicoFrame.app/Contents/MacOS/picoframe /usr/local/bin/picoframe
```

</details>

> **Note on signing:** releases are ad-hoc signed (not Apple-notarized yet). Downloads made with `curl` are not quarantined. If you downloaded the archive with a browser and macOS blocks launch, run `xattr -dr com.apple.quarantine /Applications/PicoFrame.app`. After an update macOS may ask for Screen Recording and Accessibility again.

> **Note on security:** ciphers, hashes and keys come from Apple's CommonCrypto and Security frameworks. The DTLS, SRTP and AES-GCM code around them is PicoFrame's own and has had **no independent security audit**. Use it on your own network or over a VPN, and do not expose a host to the open internet. Details: [SECURITY.md](SECURITY.md).

### Start Streaming

```sh
# Start on LAN / WireGuard / any network interface (prints tokenized Direct URL)
picoframe start --direct

# Start bound to Tailscale / overlay networking
picoframe start --tailscale

# Open the built-in native macOS viewer window
picoframe view http://127.0.0.1:17581 --title "Studio Mac"

# Install or remove the per-user LaunchAgent background service
picoframe install-service
picoframe uninstall-service
```

### Useful CLI Commands

```sh
picoframe status          # Inspect host status, listener URLs, and macOS permissions
picoframe url             # Print the active access URL / token
picoframe displays        # List physical and virtual displays
picoframe qr <url>        # Print a UTF-8 QR code in the terminal for phone/tablet pairing
picoframe wake <mac>      # Send a Wake-on-LAN magic packet
```

---

## How PicoFrame Compares

Mac versions only, checked on 30 December 2026 against official downloads and documentation. "—" means we did not find it there.

| | **PicoFrame** 0.1.7 | [TailRemote](https://github.com/LewisOrton/tailremote) 2.5.1 | Moonlight 6.2.0 + Sunshine 2026.914 | RustDesk 1.5.5 | Parsec | TeamViewer 15 | Apple Screen Sharing |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Mac download** | 462 KiB (host + viewer) | 519 KiB (host) | [74.7 MiB](https://github.com/moonlight-stream/moonlight-qt/releases) (viewer) + [38.5 MiB](https://github.com/LizardByte/Sunshine/releases) (host) | [30.0 MiB](https://github.com/rustdesk/rustdesk/releases) | [3.3 MiB](https://parsec.app/downloads) | [133 MiB](https://www.teamviewer.com/en-us/download/macos/) | Part of macOS |
| **How you view a Mac** | Browser or built-in native window | Browser, or separate native apps | Moonlight app | App; [web client](https://rustdesk.com/web/) in preview | App; the web app [cannot join Macs](https://support.parsec.app/hc/en-us/articles/32381650129300-Use-the-Web-App-browser) | App or web client | Built-in app |
| **Hide the remote Mac's screen** | Yes | — | — | [Yes](https://github.com/rustdesk/rustdesk/pull/14102) | [Warp or Teams plan](https://support.parsec.app/hc/en-us/articles/32361381211284-Privacy-Mode) | [Paid plans](https://www.teamviewer.com/en-us/global/support/knowledge-base/teamviewer-remote/security/teamviewer-black-screen/) | [Yes](https://support.apple.com/guide/mac-help/screen-sharing-type-options-on-mac-mchl1883115d/mac), in High Performance mode |
| **Virtual display on the Mac** | Yes, can follow the window size | Yes, can match the viewer | — | — | [Warp or Teams plan](https://support.parsec.app/hc/en-us/articles/32381394408596-Parsec-App-for-macOS), beta | — | [Yes](https://support.apple.com/guide/mac-help/share-the-screen-of-another-mac-mh14066/mac), can follow the window size |
| **Shared clipboard** | Yes | Yes | — | Yes | Yes | [Yes](https://www.teamviewer.com/en-au/global/support/knowledge-base/teamviewer-remote/remote-control/control-clipboard-sync-during-remote-support-sessions/) | Yes |
| **Vendor account** | No | No | No | No | Required | Required to connect out | No |
| **Hosts other than macOS** | No | Windows, Linux | Windows, Linux, FreeBSD | Windows, Linux | Windows | Windows, Linux | No |
| **Open source** | AGPL-3.0 | AGPL-3.0 | GPL-3.0 | AGPL-3.0 | No | No | No |

If both Macs have Apple silicon and a fast network, try Apple's High Performance screen sharing first: it is already installed. PicoFrame is for viewing from any browser, for up to 120 fps (Apple documents 30 or 60), and for keeping the host small.

Something wrong or out of date? Please [open an issue](https://github.com/viktor-silakov/picoframe/issues).

---

## Performance & Resource Benchmarks

### Live Host Benchmarks (Calm Apple Silicon Hosts)

Measured against `PicoFrame.app` (`--release --opt z --lto full`) on calm Apple Silicon hosts with full load disclosure (`1728×1116` ProMotion 120 Hz continuous CoreAnimation motion, zero-alloc poll buffers, RTP burst pacing, TWCC/OWD BWE, Opus silence DTX, and `2 ms` `kqueue` media tick):

1. **Cross-Machine Wi-Fi LAN — Chrome Viewer (`Apple M2 Pro` 12-core host, load `2.3–2.8` → `Apple M1 Pro` 10-core viewer, load `2.1–2.4`)** — 10 s steady-state `RTCPeerConnection.getStats()` at `60 fps` and `120 fps` + 48 kHz stereo Opus.
2. **Same-Machine Loopback — Chrome Viewer (`Apple M2 Pro` 12-core, load `1.9–2.6`)** — 10 s steady-state `60 fps` / `120 fps` + HTTP/1.1 Keep-Alive throughput (`1,500` requests).
3. **Same-Machine Loopback — Native `WKWebView` Viewer (`Apple M2 Pro` 12-core, load `2.2–2.7`)** — 10 s steady-state `60 fps` / `120 fps` via `picoframe view --headless`.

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
| **Host Process RAM (RSS) / Idle CPU** | **63.9 MiB** (`0.7%` idle CPU) | **63.5 MiB** (`0.7%` idle CPU) | **67.3 MiB** | Zero-alloc poll buffers (0 leaks in multi-hour runs) |
| **Live FPS Switch Latency (`5 ↔ 60 fps`)** | — | **9.7–15.5 ms** | **9.7–15.5 ms** | Non-blocking `SCStreamConfiguration` update |
| **Graceful Session Cleanup (`SIGTERM`)** | — | — | **0.01–0.10 s** | Synchronous `DELETE /api/sessions/<id>`, 0 zombies |
| **HTTP/1.1 Keep-Alive API** | — | **14,014 req/s (`0.07 ms/req`)** | — | Pure Blood `std.sys.Poll` (`kqueue`) |
| **Impaired Network E2E (5% loss, 180 ms RTT)** | — | **100% NACK recovery, 0% audio ROC error** | — | BWE → VideoToolbox 10% hysteresis throttling |

---

## Build from Source

### Toolchain

- macOS 14.0+ with Xcode Command Line Tools (`clang`, `strip`, `codesign`)
- [Blood](https://blood-lang.org) compiler (`0.0.23`)
- Python 3 (used by `scripts/minify-web.py` and headless E2E scripts)
- Node.js with npm (installs the pinned `esbuild` and `terser` used by `build-app.sh`)

### Build, Test & Package

```sh
# 1. Type-check and run all 267 Blood workspace unit & integration tests
blood check && blood test

# 2. Verify C/Obj-C bridge syntax and web minifier
clang -Wall -Wextra -Werror -fsyntax-only pkg/rtc_dtls/dtls_p256.c
clang -Wall -Wextra -Werror -fobjc-arc -Oz -fsyntax-only pkg/tr_macos/macos_bridge.m
python3 scripts/minify-web.py --check web

# 3. Build, strip, minify web assets, ad-hoc sign PicoFrame.app, and create .tar.xz
npm ci --prefix scripts/web-tools   # once
./build-app.sh

# 4. Run headless local security (16 checks), auto-reconnect / SIGTERM, long outage (4 checks), and native viewer (6 checks) E2E suites
python3 scripts/e2e-security.py
python3 scripts/e2e-reconnect.py
python3 scripts/e2e-outage.py
python3 scripts/e2e-stalled-host.py
python3 scripts/e2e-viewer.py
python3 scripts/e2e-curtain.py

# 5. Test install.sh offline against the local build
./scripts/test-install.sh
```

---

## Architecture

PicoFrame is structured into **22 Blood packages** in `workspace.blood` plus a zero-dependency vanilla-JS viewer in `web/`:

- **WebRTC Stack (`pkg/rtc_*`, 9 packages)**:
  - `rtc_engine` — peer connection state machine, media/data orchestration, and input/DTLS telemetry
  - `rtc_types` — shared WebRTC primitives and reusable packet buffers
  - `rtc_sdp` — SDP offer/answer parsing and generation
  - `rtc_ice` — ICE-Lite candidate handling, STUN connectivity checks, and ICE-TCP fallback
  - `rtc_dtls` — pure Blood DTLS 1.2 + AES-128-GCM paired with 146-line Apple `SecKey` P-256 (`dtls_p256.c`) and client certificate verification
  - `rtc_srtp` — RFC 3711 hardware-accelerated AES-CTR SRTP/SRTCP with ROC rollover
  - `rtc_rtp` — RTP packetization for HEVC/H.264 video and Opus audio + 2048-slot NACK/RTX ring
  - `rtc_bwe` — TWCC + OWD delay-based bandwidth estimation with hysteresis
  - `rtc_sctp` — SCTP over DTLS and WebRTC DataChannels (input, cursor, clipboard, file transfer)
- **Host, Networking & macOS Bridge (`pkg/tr_*`, 9 packages)**:
  - `tr_macos` — Objective-C/C FFI bridge (`macos_bridge.m`) linking only Apple system frameworks (`ScreenCaptureKit`, `VideoToolbox`, `AudioToolbox`, `CoreAudio`, `CoreMedia`, `CoreVideo`, `CoreGraphics`, `ApplicationServices`, `IOKit`, `AppKit`, `WebKit`, `Foundation`, `Security`, `CoreFoundation`)
  - `tr_http_server` — pure Blood `std.sys.Poll` (`kqueue`) dual-listener HTTP/1.1 & signaling server
  - `tr_tailhttp` — RFC 9112 HTTP/1.1 parser and serializer
  - `tr_json` — JSON parser and serializer for signaling and API payloads
  - `tr_settings` — host configuration persistence
  - `tr_transfer` — chunked file and clipboard transfer over DataChannel/HTTP
  - `tr_tailscale` — Tailscale / overlay interface discovery and LAN routing helpers
  - `tr_mdns` — mDNS / Bonjour LAN service advertisement
  - `tr_wol` — Wake-on-LAN magic packet sender
- **Shared Utilities (`pkg/shared_*`, 3 packages)**:
  - `shared_clock`, `shared_pacer`, `shared_qr`
- **CLI & Host Entrypoint (`pkg/picoframe_host`)**:
  - Command dispatch (`start`, `view`, `status`, `url`, `displays`, `qr`, `wake`, `curtain-helper`, `install-service`, `uninstall-service`), LaunchAgent management, and dual-listener startup.
- **Zero-Dependency Viewer (`web/`)**:
  - Vanilla HTML/CSS/ES-module client with WebRTC playback, 60 Hz cursor sync, touch & soft keyboard, HiDPI display switcher, zoom/pan, clipboard & voice-dictation paste, file drop dock, adaptive local-CPU FPS backoff, and 9 bundled languages.

---

## License & Attribution

PicoFrame is free software licensed under the **GNU Affero General Public License v3.0 (`AGPL-3.0`)** — see [`LICENSE`](LICENSE).

PicoFrame started as a port of [TailRemote](https://github.com/LewisOrton/tailremote) by LewisOrton, which is also `AGPL-3.0`:

- The web viewer in `web/` is based on TailRemote's viewer. Several files are unchanged or nearly unchanged.
- 16 of the 22 Blood packages are ported from TailRemote's C code: most of the WebRTC stack, the HTTP parser, mDNS, file transfer, settings and small utilities. The header of each file names the original.

PicoFrame adds the native macOS viewer, the Privacy Curtain and Auto-Fit virtual displays. It is a separate project and is not affiliated with TailRemote.
