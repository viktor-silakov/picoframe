# PicoFrame Project Rules

## Zero Sensitive Information Policy (Mandatory)

This repository must NEVER contain any sensitive, personal, or machine-specific information — in code, tests, docs, scripts, comments, logs, or commit messages.

Strictly forbidden:
- **Real IP addresses** (LAN IPs such as `192.168.x.x` / `10.x.x.x` / `172.16-31.x.x` from real machines, public IPs, Tailscale/WireGuard IPs). Only standard protocol/loopback/RFC 5737 documentation addresses are allowed in code and tests (`127.0.0.1`, `::1`, `0.0.0.0`, `224.0.0.251`, `255.255.255.255`, `192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`).
- **Local filesystem paths** containing usernames or machine layouts (`/Users/<name>/...`, `/home/<name>/...`). Use relative paths, `$HOME`, or `~` in documentation.
- **Usernames, real names, emails, machine hostnames, or tailnet names** (e.g. `*.ts.net` belonging to real devices). Use generic placeholders like `<your-host>.ts.net` or `example.local`.
- **Tokens, credentials, private keys, session cookies, or live URLs** containing auth tokens.

### Pre-Commit Check
Before every `git commit` or `git push`, inspect `git diff --cached` and verify no real IPs, `/Users/` paths, usernames, emails, hostnames, or tokens are present.

Turn on the hook with `git config core.hooksPath .githooks`. It stops a commit that adds a home folder path, a real IP address, an email, a tailnet name or a token. It cannot see names, hostnames, images or commit messages, so still look at the diff yourself. After changing the check, run `python3 scripts/test-private-data.py`.

## Verification & Local-Only Testing (No CI)

- **Do NOT add GitHub Actions / cloud CI workflows** (`.github/workflows/*`). All builds, tests, privacy audits, and benchmarks are run **locally**.
- Before every `git commit` or `git push`:
  1. Run `blood check && blood test` locally.
  2. Run `clang -Wall -Wextra -Werror -fsyntax-only pkg/rtc_dtls/dtls_p256.c` and `clang -Wall -Wextra -fobjc-arc -Oz -fsyntax-only pkg/tr_macos/macos_bridge.m` if C/ObjC files changed.
  3. Inspect `git diff --cached` against the Zero Sensitive Information Policy above.
- Keep all E2E tests strictly headless (`scripts/e2e-security.py`, `scripts/e2e-reconnect.py` using `picoframe view --headless`): never show visible test windows or steal window focus during tests.
- Keep `build-app.sh` self-contained (no `../` references outside this repository).
- Use `$project-backlog` and `backlog summary`. Search before logging transport or rendering gaps with a synthetic setup, baseline and target. Keep measurements anonymous. Record the result and run `backlog check` before handoff.
