#!/bin/bash
# Offline tests for install.sh. Uses the local build and temporary folders only.
# shellcheck disable=SC2016,SC2034  # checks are strings for eval
set -euo pipefail
cd "$(dirname "$0")/.."
ASSET="PicoFrame-macos-arm64.tar.xz"
[[ -f "dist/$ASSET" ]] || { echo "ERROR: run ./build-app.sh first" >&2; exit 2; }
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/rel" "$T/home" "$T/my apps" "$T/bin"
cp "dist/$ASSET" "$T/rel/"
(cd "$T/rel" && shasum -a 256 "$ASSET" > SHA256SUMS.txt)
export HOME="$T/home" PICOFRAME_BASE_URL="file://$T/rel" PICOFRAME_APP_DIR="$T/my apps" PICOFRAME_BIN_DIR="$T/bin"
APP="$T/my apps/PicoFrame.app"
failed=0
check() { if eval "$2"; then echo "PASS: $1"; else echo "FAIL: $1"; failed=1; fi; }
run() { bash -s -- "$@" < install.sh > "$T/out" 2>&1; }

run; check "fresh install through a pipe" '"$T/bin/picoframe" --version | grep -q "PicoFrame Host"'
check "signature is valid" 'codesign --verify --deep --strict "$APP"'
touch "$APP/old-file"
run; check "update replaces the old app" '[[ ! -e "$APP/old-file" ]] && grep -q "restart it" "$T/out"'

PATH=/usr/bin:/bin run && short=1 || short=0
check "works when /usr/sbin is not in PATH" '[[ $short == 1 ]] && grep -q "^Installed" "$T/out"'

touch "$APP/keep"
printf 'x' >> "$T/rel/$ASSET"
if run; then bad=0; else bad=1; fi
check "wrong checksum stops and keeps the old app" '[[ $bad == 1 && -e "$APP/keep" ]] && grep -q "Checksum does not match" "$T/out"'
rm "$T/rel/$ASSET"
if run; then bad=0; else bad=1; fi
check "failed download keeps the old app" '[[ $bad == 1 && -e "$APP/keep" ]]'
check "no temporary files left" '[[ -z "$(ls -A "$T/my apps" | grep -v "^PicoFrame.app$")" ]]'

# Releases up to v0.1.6 have only a .tar.gz archive.
OLD_ASSET="PicoFrame-macos-arm64.tar.gz"
tar -C dist -czf "$T/rel/$OLD_ASSET" PicoFrame.app
(cd "$T/rel" && shasum -a 256 "$OLD_ASSET" > SHA256SUMS.txt)
run; check "installs an older .tar.gz release" '[[ ! -e "$APP/keep" ]] && grep -q "^Installed" "$T/out"'

lines=$(($(wc -l < install.sh) - 3))
head -n "$lines" install.sh | HOME="$T/home2" PICOFRAME_APP_DIR="$T/cut" bash > "$T/out" 2>&1 || true
check "partly downloaded script does nothing" '[[ ! -e "$T/cut" ]]'

run --uninstall; check "uninstall removes the app and the command" '[[ ! -e "$APP" && ! -L "$T/bin/picoframe" ]]'
echo "mine" > "$T/bin/picoframe"
run --uninstall; check "uninstall keeps a foreign file" '[[ "$(cat "$T/bin/picoframe")" == mine ]]'
exit "$failed"
