# Ревизии

## 2026-12-30 · Audit Remaining Batch (R-003, R-016, R-017, R-018)

Closed R-003 (SCTP reliability, OOO gap-block SACK, vtag/cookie/FORWARD-TSN), R-016 (RFC 4588 RTX NACK with fresh TWCC seqs, BWE overuse/ALR/episode fixes, pacer 500 kbps floor + WouldBlock retry, ICE-Lite SDP, UDP nomination lock, TCP accept/read isolation), R-017 (cached non-blocking display count + async curtain reaping), and R-018 (touchViewer srcObject fix, AudioContext/BroadcastChannel cleanup, CSP, 429 auth rate-limiting, directory upload, JS/HTML minifier fixes, strict build-app.sh). Verified locally: clang -Werror (0 warnings), minify-web.py --check web (22 JS), blood test (267/267), ./build-app.sh, e2e-security.py (25/25), e2e-reconnect.py, e2e-stalled-host.py (3/3), test-install.sh (10/10).

1. R-002 — Virtual display HiDPI 2x mode persistence after Auto-Fit / 2x toggle (requires live macOS virtual display verification).
2. R-007 — Reconnect check on a covered or minimized viewer window (requires interactive visible window on a free Mac).

Decision: Keep R-002 and R-007 queued at P2 until interactive macOS display/window testing is scheduled; no headless-verifiable audit items remain.
Next review: After live macOS virtual display / visible window verification session or next release cycle.
