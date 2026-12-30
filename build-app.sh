#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

BLOOD_BIN="${BLOOD:-$HOME/.blood/bin/blood}"
if [[ ! -x "$BLOOD_BIN" ]]; then
    echo "Error: Blood compiler not found or not executable at $BLOOD_BIN" >&2
    exit 1
fi

# The built-in fallback minifier makes the archive about 33 KiB bigger, so a release build must not use it silently.
WEB_TOOLS="$PWD/scripts/web-tools/node_modules/.bin"
export ESBUILD_PATH="${ESBUILD_PATH:-$WEB_TOOLS/esbuild}"
export TERSER_PATH="${TERSER_PATH:-$WEB_TOOLS/terser}"
export PICOFRAME_REQUIRE_MINIFIERS=1
if [[ ! -x "$ESBUILD_PATH" || ! -x "$TERSER_PATH" ]]; then
    echo "Error: esbuild and terser are required. Install the pinned versions once:" >&2
    echo "  npm ci --prefix scripts/web-tools" >&2
    exit 1
fi

APP_DIR="dist/PicoFrame.app"
BIN_PATH="$APP_DIR/Contents/MacOS/picoframe"
RESOURCES_DIR="$APP_DIR/Contents/Resources"
WEB_STAGE="$RESOURCES_DIR/Web"
ARCHIVE_PATH="dist/PicoFrame-macos-arm64.tar.xz"

rm -rf "$APP_DIR" "$ARCHIVE_PATH"
mkdir -p "$APP_DIR/Contents/MacOS" "$WEB_STAGE"

echo "Building picoframe_host.main (release, opt=z, lto=full)..."
"$BLOOD_BIN" build picoframe_host.main --release --opt z --lto full -o "$BIN_PATH"

echo "Stripping binary..."
strip "$BIN_PATH"

cat > "$APP_DIR/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.picoframe.host</string>
    <key>CFBundleExecutable</key>
    <string>picoframe</string>
    <key>CFBundleName</key>
    <string>PicoFrame</string>
    <key>CFBundleDisplayName</key>
    <string>PicoFrame</string>
    <key>CFBundleIconFile</key>
    <string>PicoFrame.icns</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.7</string>
    <key>CFBundleVersion</key>
    <string>0.1.7</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>PicoFrame captures your screen to stream it to connected remote viewers.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>PicoFrame connects your browser to this Mac over your local or Tailscale network.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>Stream this Mac’s system audio when the viewer turns sound on.</string>
</dict>
</plist>
EOF

if [[ -f "./assets/PicoFrame.icns" ]]; then
    cp "./assets/PicoFrame.icns" "$RESOURCES_DIR/PicoFrame.icns"
fi

if [[ -d "./web" ]]; then
    rsync -a --delete "./web/" "$WEB_STAGE/"
    if [[ -f "./scripts/minify-web.py" ]]; then
        if ! python3 ./scripts/minify-web.py "$WEB_STAGE"; then
            echo "Error: minify-web.py failed; refusing to package unminified/invalid web assets" >&2
            exit 1
        fi
    fi
fi

echo "Signing $APP_DIR (ad-hoc)..."
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
touch "$APP_DIR"

# Do not store the builder's user name or local file metadata in the public archive.
tar -C dist --uid 0 --gid 0 --uname root --gname wheel \
    --no-mac-metadata --no-xattrs -cf - PicoFrame.app |
    python3 -c '
import lzma, sys
# lc=2, lp=2 suits 4-byte arm64 instructions. CRC32 is readable by every liblzma.
filters = [{"id": lzma.FILTER_LZMA2, "preset": 9 | lzma.PRESET_EXTREME, "lc": 2, "lp": 2, "pb": 2}]
sys.stdout.buffer.write(lzma.compress(sys.stdin.buffer.read(), check=lzma.CHECK_CRC32, filters=filters))
' > "$ARCHIVE_PATH"

bin_bytes=$(stat -f%z "$BIN_PATH")
app_bytes=$(find "$APP_DIR" -type f -exec stat -f%z {} + | awk '{s+=$1} END {print s+0}')
app_du=$(du -sh "$APP_DIR" | awk '{print $1}')
archive_bytes=$(stat -f%z "$ARCHIVE_PATH")

format_size() {
    awk -v b="$1" 'BEGIN { printf "%d bytes (%.2f KiB / %.2f MiB)", b, b/1024, b/1048576 }'
}

echo ""
echo "Packaging complete: $APP_DIR"
echo "  Stripped binary : $(format_size "$bin_bytes")  [$BIN_PATH]"
echo "  Total .app      : $(format_size "$app_bytes"), du=$app_du  [$APP_DIR]"
echo "  Archive .tar.xz : $(format_size "$archive_bytes")  [$ARCHIVE_PATH]"
