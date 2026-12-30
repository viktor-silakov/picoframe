# Changelog

All notable changes to PicoFrame will be documented in this file.

## [0.1.7] - 2026-12-30

### Added
- **One-click privacy curtain:** a button in the browser toolbar and in the title bar of the native viewer. It follows the real state, also when someone exits the curtain on the host.
- **Glass curtain (optional):** a heavily blurred live picture instead of black. The curtain window stays opaque, and any capture failure leaves it black. Black is still the default.

### Changed
- **Smaller download:** the release archive is now `.tar.xz`, the web files are always bundled with the pinned `esbuild` and `terser`, and leftover symbol names are stripped. The download shrinks from 610 KiB to 462 KiB, with the new curtain included. `install.sh` still installs older `.tar.gz` releases.
- `build-app.sh` stops with an error when `esbuild` or `terser` is missing instead of quietly making a bigger archive.

## [0.1.6] - 2026-12-30

### Security
- Enforced client certificate signature verification (`CertificateVerify`) and Extended Master Secret during DTLS 1.2 handshakes, fixed SRTP/SRTCP replay-window edge cases and roll-over handling, and added `Content-Security-Policy` headers on `index.html`.
- Added brute-force rate limiting (`429 RATE_LIMITED` with `Retry-After`) on `POST /api/auth` and `/T/<token>` after 5 consecutive invalid attempts.
- Fixed percent-decoding before file upload path validation, restricted Wake-on-LAN broadcast targets to local/LAN addresses, blocked deleting an actively streamed virtual display (`409`), and prevented unauthenticated TCP sockets from attaching to established UDP sessions.

### Fixed
- **Reliable SCTP DataChannels:** added outbound retransmission with exponential RTO (`250 ms` base), SACK gap-block pruning and fast retransmit, inbound out-of-order buffering with RFC 4960 SACK gap blocks, `FORWARD-TSN` handling, verification tag checks, and 60-second cookie expiry.
- **WebRTC media, BWE, and ICE:** enabled RFC 4588 RTX NACK retransmissions with fresh TWCC sequence numbers, fixed BWE `sent_bps` coalescing, overuse deceleration reset, episode baseline tracking, and idle ALR jitter protection, lowered the pacer floor to `500 kbps` with `WouldBlock` retry, emitted `a=ice-lite`, locked UDP nomination against stray STUN checks, and isolated TCP frame polling from UDP packet counts.
- **macOS bridge & host stability:** cached warm display count snapshots (500 ms TTL with non-blocking refresh) and moved Privacy Curtain shutdown reaping off the media loop, fixed concurrent display-query thread safety, added live direct-listener rebind on `/api/direct` changes, and preserved all 9 local UI language packs in the packaged `.app` bundle.
- **Web viewer & build tooling:** stopped resetting `video.srcObject` on touch visibility restores, cleaned up `AudioContext` and `BroadcastChannel` on teardown/pagehide, added `X-Entry-Type: directory` support for folder uploads, fixed JS/HTML minifier edge cases, removed network `npx` fallback from the minifier, and made `build-app.sh` fail fast on minification errors.

## [0.1.5] - 2026-12-30

### Fixed
- Caps Lock keyboard layout switching between macOS Macs no longer double-fires on key release or drifts out of sync.
- The native macOS viewer now tracks the local input source ID and sends the explicit target layout class (ASCII vs non-ASCII) when the input source changes, with a single-flight fallback for Caps Lock taps.
- The macOS host now accepts explicit input-source switch commands (binary input tag `0x09`), checks only enabled layouts, and verifies/retries `TISSelectInputSource` once if macOS did not immediately update the active layout.
- Browser viewers now trigger Caps Lock layout switching on `keydown` only (ignoring `keyup` and key repeat).

## [0.1.4] - 2026-12-30

### Fixed
- The viewer window is no longer blank when the other Mac does not answer. It says what is wrong (no answer, or nothing listening at the address), keeps trying, and opens the desktop when the Mac is back.
- The host no longer freezes when macOS is slow to answer display queries. It waits up to 1.5 seconds, still serves the page, and the page explains the problem and reconnects when macOS recovers.

### Changed
- PicoFrame has its own app and web icon. Before, it used the TailRemote logo.
- The host asks macOS for the display list only for the page itself, not for every script and icon.

## [0.1.3] - 2026-12-30

### Fixed
- The viewer no longer gives up after a long outage. After 2 minutes of fast retries it shows **Connection lost** and checks the host every 15 seconds. When the host answers, it reconnects without a click. The same happens if **Reconnect** was pressed while the host was still away.
- If the streamed display is gone when the host is back, the viewer opens the main display instead of stopping with an error. With Auto-Fit on, it creates a new Auto-Fit display.

## [0.1.2] - 2026-12-29

### Fixed
- `install.sh` no longer says "PicoFrame needs a Mac with Apple Silicon" on a supported Mac when `/usr/sbin` is not in `PATH`.
- Native viewer: **Screenshot**, **Record** and files offered by the host are now saved to Downloads. Before, the viewer said "saved" but wrote no file. The message now appears only after the file is written.

### Changed
- The release archive no longer contains local macOS file metadata, so it is slightly smaller.

## [0.1.1] - 2026-12-29

### Added
- `install.sh`: install, update or uninstall with one `curl | bash` command. It verifies the SHA-256 checksum and does not use `sudo`.

### Fixed
- HEVC: the SDP answer and the encoder now use the same codec. Before, choosing HEVC could give a black picture.
- Clipboard, live window title and audio preferences now work in the native viewer when it is opened on a LAN URL, not only on loopback. Only the exact origin that was opened gets access.
- The release archive no longer stores the builder's user name as the file owner.

## [0.1.0] - 2026-12-29

First public release of PicoFrame for macOS (Apple Silicon `arm64`).

### Highlights
- **Single-binary host + native `WKWebView` viewer** (`808.8 KiB` stripped binary, `579.0 KiB` `.tar.gz` `.app` bundle) written in Blood `0.0.23` with zero third-party dynamic libraries.
- **Custom zero-MbedTLS WebRTC stack**: pure Blood DTLS 1.2 + AES-128-GCM paired with Apple `SecKey` P-256, hardware AES-CTR SRTP/SRTCP (RFC 3711), ICE-Lite UDP + ICE-TCP fallback, SCTP DataChannels, 2048-slot NACK/RTX retransmission ring, RTP pacing, and TWCC/OWD bandwidth estimation.
- **120 fps hardware video & Opus audio**: `ScreenCaptureKit` + `VideoToolbox` HEVC/H.264, 48 kHz stereo `AudioToolbox` Opus with silence DTX (`-98%` idle audio packets), 0–150% Web Audio client gain boost, and CoreAudio **Mute Host** toggle.
- **Crash-proof macOS Privacy Curtain**: blacks out the physical host monitor while keeping the remote stream clear via `ScreenCaptureKit` `excludingWindows`, with automatic recovery on disconnect, crash, or local escape hotkey.
- **Native macOS viewer UX**: native titlebar quick controls (Stream, Audio, Mute), Dock tile session badge, live session title/subtitle/tooltip, Window menu, and `--headless` mode for automated testing.
- **Daily-driver input & display polish**:
  - Dynamic in-place `CGVirtualDisplay` HiDPI Auto-Fit resizing
  - Non-blocking `~10 ms` live FPS updates (`5 / 30 / 60 / 90 / 120 fps`) and background power save
  - Local-CPU adaptive FPS backoff (`120 → 60 → 30 fps`) with explicit `(local)` vs `(net)` drop attribution in HUD and telemetry panel
  - Bidirectional clipboard (2 MiB text + 4 MiB PNG) with synchronous `Cmd+V` capture for instant voice dictation paste
  - Full keyboard & mouse fidelity: `CapsLock` layout switching, Cyrillic/RU `Cmd` shortcuts, double/triple-click `clickState`, side mouse buttons, 60 Hz single-cursor shape sync, and live modifier flag sync on mouse events
  - View-Only mode, Lock-on-Exit, zero-host-load local screenshot/recording, drag-and-drop file transfers, mDNS discovery, terminal UTF-8 QR pairing, and Wake-on-LAN
- **Offline-first & private**: zero cloud accounts, zero telemetry, zero external CDN calls (all 9 UI language packs served locally from the host).
- **Verified locally**: 258 Blood workspace unit/integration tests, 16 headless security E2E checks, and headless auto-reconnect + `SIGTERM` cleanup E2E tests.
