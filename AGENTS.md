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

## Verification
- Run `blood check && blood test` before committing.
- Keep `build-app.sh` self-contained (no `../` references outside this repository).
