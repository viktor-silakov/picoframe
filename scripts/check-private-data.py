#!/usr/bin/env python3
"""Refuse a commit that adds private data. The rules are in AGENTS.md.

Checks the lines and file names staged for commit. Prints the place and the kind
of a finding, never the value itself. A value that HEAD already contains passes,
except tokens. Binary files, such as screenshots, need a look by eye.
"""
import ipaddress
import re
import subprocess
import sys

PATH = re.compile(r"/(?:Users|home)/([A-Za-z0-9._-]+)")
PATH_OK = {"user", "username", "name", "example", "shared"}

IPV4 = re.compile(r"(?<![\w.])(?<!Chrome/)(?<!Safari/)(?<!Version/)(\d{1,3}(?:\.\d{1,3}){3})(?![\w]|\.\d)")
IPV6 = re.compile(r"(?<![\w:.])((?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4})(?![\w:])")
# Loopback, multicast and netmasks say nothing about a machine. The rest is RFC 5737 and RFC 3849.
NET_OK = [ipaddress.ip_network(n) for n in (
    "0.0.0.0/32", "127.0.0.0/8", "224.0.0.0/4", "255.0.0.0/8",
    "192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24", "2001:db8::/32")]
RANGE_OK = {"10.0.0.0", "100.64.0.0", "169.254.0.0", "172.16.0.0", "192.168.0.0",
            "2000::", "fc00::", "fd00::", "fe80::", "fd7a:115c:a1e0::"}
NET6_BAD = [ipaddress.ip_network(n) for n in ("2000::/3", "fc00::/7", "fe80::/10")]

MAIL = re.compile(r"([A-Za-z0-9._%+-]+)@((?:[A-Za-z0-9-]+\.)+([A-Za-z]{2,}))")
MAIL_OK = re.compile(r"(?:^|\.)example\.(?:com|org|net)$|\.(?:example|test|invalid|local)$", re.I)
FILE_EXT = {"png", "jpg", "jpeg", "gif", "webp", "svg", "icns", "js", "css"}  # icon@2x.png

TAILNET = re.compile(r"([A-Za-z0-9-]+)\.ts\.net\b", re.I)
TAILNET_OK = {"example", "tailnet", "tail1234"}

TOKEN = re.compile(
    r"\bgh[pousr]_[A-Za-z0-9]{20,}|\bgithub_pat_[A-Za-z0-9_]{20,}|\bsk-[A-Za-z0-9_-]{20,}"
    r"|\bAKIA[0-9A-Z]{16}\b|\bxox[abprs]-[A-Za-z0-9-]{10,}|-----BEGIN [A-Z ]*PRIVATE KEY"
    r"|https?://[^\s\"'<>]*(?:/T/|[?&]token=)[A-Za-z0-9_-]{8,}")


def address_ok(text):
    if text.lower() in RANGE_OK:
        return True
    try:
        ip = ipaddress.ip_address(text)
    except ValueError:
        return True  # a version number or a time
    if any(ip.version == net.version and ip in net for net in NET_OK):
        return True
    return ip.version == 6 and not any(ip in net for net in NET6_BAD)


def findings(line):
    """Yield the kind and the value of each private item in a line."""
    for m in PATH.finditer(line):
        if m.group(1).lower() not in PATH_OK:
            yield "home folder path", m.group(0)
    for rx in (IPV4, IPV6):
        for m in rx.finditer(line):
            if not address_ok(m.group(1)):
                yield "IP address", m.group(1)
    for m in MAIL.finditer(line):
        user, domain, tld = m.groups()
        if user != "git" and tld.lower() not in FILE_EXT and not MAIL_OK.search(domain):
            yield "email", m.group(0)
    for m in TAILNET.finditer(line):
        if m.group(1).lower() not in TAILNET_OK:
            yield "tailnet name", m.group(0)
    if TOKEN.search(line):
        yield "token or key", None


def git(*args):
    out = subprocess.run(["git", "-c", "core.quotePath=false", *args], stdout=subprocess.PIPE, check=True).stdout
    return out.decode("utf-8", "replace")


def staged():
    for name in git("diff", "--cached", "--name-only", "-z", "--diff-filter=ACMR").split("\0"):
        if not name:
            continue
        yield name, 0, name
        diff = git("diff", "--cached", "-U0", "--no-color", "--no-ext-diff", "--no-textconv", "--", name)
        number = None  # None until the first hunk, so the +++ header is not content
        for line in diff.split("\n"):
            hunk = re.match(r"@@ -\S+ \+(\d+)", line)
            if hunk:
                number = int(hunk.group(1))
            elif number is not None and line.startswith("+"):
                yield name, number, line[1:]
                number += 1


def published(value):
    """True if HEAD already has this value as a whole word."""
    return value is not None and subprocess.run(
        ["git", "grep", "-qwF", "-e", value, "HEAD"], stderr=subprocess.DEVNULL).returncode == 0


def main():
    found = {(name, number, kind) for name, number, line in staged()
             for kind, value in findings(line) if not published(value)}
    for name, number, kind in sorted(found):
        # A file name can be the private part itself, so do not print it.
        print(f"private data: {f'{name}:{number}' if number else 'a staged file name'}: {kind}", file=sys.stderr)
    if found:
        print("Commit stopped. Use a placeholder from AGENTS.md, such as <name>, 192.0.2.1 or"
              " user@example.com.", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
