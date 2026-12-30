#!/usr/bin/env python3
"""Commit samples through the real pre-commit hook in a temporary repository."""
import os
import shutil
import subprocess
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# Samples are glued together so that this file passes the check itself.
D, AT, U = ".", "@", "/Us" + "ers/"

STOP = {
    "macOS home path": f"open {U}somebody/Projects/app",
    "Linux home path": "open /ho" + "me/somebody/app",
    "LAN address": D.join(["192", "168", "7", "23"]),
    "address in a URL": "http://" + D.join(["10", "1", "2", "3"]) + ":7444/",
    "Tailscale address": D.join(["100", "101", "102", "103"]) + ",",
    "public address at the end of a sentence": "Host " + D.join(["8", "8", "4", "4"]) + ".",
    "Tailscale IPv6": "fd7a:115c:" + "a1e0::beef:1",
    "public IPv6 in brackets": "[2a00:1450:" + "4001::200e]",
    "email": f"somebody{AT}gmail{D}com",
    "tailnet name": "my-mac.tail9f3a2" + ".ts.net",
    "GitHub token": "gh" + "p_" + "a1B2" * 9,
    "private key": "-----BEGIN EC " + "PRIVATE KEY-----",
    "live link": "http://localhost:7444/" + "T/a1B2c3D4e5",
    "line that looks like a diff header": f"++ b{U}somebody/x",
}
PASS = {
    "placeholders": f"{U}<name>/x /home/user/x $HOME ~/x {U}Shared/x",
    "documentation addresses": "192.0.2.7 198.51.100.7 203.0.113.7 2001:db8::7",
    "loopback, multicast and netmask": "127.0.0.1 ::1 0.0.0.0 224.0.0.251 255.255.255.0",
    "standard ranges": "10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10",
    "IPv6 ranges": "fc00::/7 fe80::/10 fd7a:115c:a1e0::/48",
    "versions and times": "v1.2.3 Chrome/149.0.0.0 1.2.3.4.5 12:34:56",
    "sample emails": f"user{AT}example.com git{AT}github.com icon{AT}2x.png {AT}types/node",
    "sample tailnet": "<your-host>.ts.net box.example.ts.net",
    "token in code": "href = '/api/files/download?token=' + encodeURIComponent(file.token)",
}


def main():
    repo = tempfile.mkdtemp(prefix="pf-private-data-")
    # An empty HOME skips personal Git settings and the optional personal check.
    env = dict(os.environ, HOME=repo, GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    failed = 0

    def git(*args, check=True):
        return subprocess.run(["git", "-c", "user.name=test", "-c", "user.email=test" + AT + "example.com", *args],
                              cwd=repo, env=env, check=check, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def commit(name, text):
        with open(os.path.join(repo, name), "w") as f:
            f.write(text + "\n")
        git("add", "--", name)
        done = git("commit", "-m", "sample", check=False)
        if done.returncode:
            git("reset", "-q", "--hard")
        return done.returncode, done.stdout.decode()

    def expect(title, ok, detail=""):
        nonlocal failed
        failed += not ok
        print(("PASS " if ok else "FAIL ") + title + ("" if ok else "\n" + detail))

    try:
        git("init", "-q")
        os.mkdir(os.path.join(repo, "scripts"))
        shutil.copy(os.path.join(ROOT, "scripts/check-private-data.py"), os.path.join(repo, "scripts"))
        shutil.copytree(os.path.join(ROOT, ".githooks"), os.path.join(repo, ".githooks"))
        git("add", ".")
        git("commit", "-qm", "base")
        git("config", "core.hooksPath", ".githooks")

        for title, text in STOP.items():
            code, out = commit("sample.txt", "first line\n" + text)
            expect("stops: " + title, code != 0 and "private data: sample.txt:2:" in out and text not in out, out)
        for title, text in PASS.items():
            code, out = commit("sample.txt", text)
            expect("passes: " + title, code == 0, out)

        code, out = commit("somebody" + AT + "gmail.com.txt", "x")
        expect("stops: email in a file name", code != 0 and "gmail" not in out, out)

        old, token = STOP["LAN address"], STOP["GitHub token"]
        with open(os.path.join(repo, "old.txt"), "w") as f:
            f.write(old + "\n" + token + "\n")
        git("add", "old.txt")
        git("commit", "-qnm", "history")
        code, out = commit("sample.txt", "moved " + old)
        expect("passes: address that is already in the repository", code == 0, out)
        code, out = commit("sample.txt", old[:-1])
        expect("stops: address that is only a part of an old one", code != 0, out)
        code, out = commit("sample.txt", "moved " + token)
        expect("stops: token that is already in the repository", code != 0, out)
    finally:
        shutil.rmtree(repo)
    raise SystemExit(1 if failed else 0)


if __name__ == "__main__":
    main()
