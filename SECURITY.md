# Security Policy

## Security Model

PicoFrame is designed for private, direct peer-to-peer macOS remote desktop access with a minimal attack surface:

- **Transport encryption**: Every WebRTC media and DataChannel session is encrypted end-to-end with DTLS 1.2 (`TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256`) + client certificate fingerprint verification + RFC 3711 SRTP/SRTCP.
- **Authentication**: Direct LAN listeners and primary token-protected endpoints require bearer/passcode authentication verified in constant time. Tokens are redacted from host stdout/stderr and written only to `0600` link files when requested.
- **Minimal dependencies**: Zero third-party dynamic libraries (`libwebrtc`, MbedTLS, OpenSSL, Electron, Chromium). Only Apple system frameworks and pure Blood protocol code are linked.
- **Zero phone-home**: No cloud control plane, no analytics, no telemetry, and no external CDN asset fetches.
- **Filesystem hardening**: Static web serving rejects path traversal and symlinks escaping `web_dir`; file transfers validate destination paths strictly.
- **Crash-proof Privacy Curtain**: Managed through a dedicated helper bound to the host/session lifecycle so the physical screen is never left permanently blacked out if the host or viewer exits unexpectedly.

## Known Limits

- **No independent audit**: AES, HMAC, SHA-256 and P-256 operations use Apple's CommonCrypto and Security frameworks. The DTLS 1.2, SRTP and AES-GCM (GHASH) code around them is PicoFrame's own and has not been audited by a third party.
- **Plain HTTP on direct URLs**: the media and data channels are encrypted, but the page itself is loaded over `http`. On a network you do not trust, someone could read the access token or replace the page.
- **Recommended use**: your own LAN or a VPN such as Tailscale or WireGuard. Do not expose a host to the open internet.

## Supported Versions

| Version | Supported |
| :--- | :--- |
| `0.1.x` (`main`) | Yes |

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Instead, report vulnerabilities privately via **GitHub Security Advisories** ("Report a vulnerability" on the repository Security tab) with:
- A clear description of the issue and affected component (`rtc_dtls`, `rtc_srtp`, `tr_http_server`, `picoframe_host`, `tr_macos`, or `web/`).
- Minimal reproduction steps or proof-of-concept.
- macOS version and PicoFrame commit/release version.

We aim to acknowledge reports within 72 hours and ship a verified fix before public disclosure.
