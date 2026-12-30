#!/bin/bash
# PicoFrame installer for macOS 14+ on Apple Silicon. No sudo.
#
#   Install or update:
#     curl -fsSL https://raw.githubusercontent.com/viktor-silakov/picoframe/main/install.sh | bash
#   Uninstall:
#     curl -fsSL https://raw.githubusercontent.com/viktor-silakov/picoframe/main/install.sh | bash -s -- --uninstall
#
# Optional environment variables:
#   PICOFRAME_VERSION   release tag, for example v0.1.1 (default: latest)
#   PICOFRAME_APP_DIR   folder for PicoFrame.app (default: /Applications, or ~/Applications)
#   PICOFRAME_BIN_DIR   folder for the picoframe command
#   PICOFRAME_BASE_URL  download from another location (used by the tests)
set -euo pipefail

REPO_URL="https://github.com/viktor-silakov/picoframe"
STAGE=""

say() { printf '%s\n' "$*"; }
die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
cleanup() { if [[ -n "$STAGE" ]]; then rm -rf "$STAGE"; fi; }
trap cleanup EXIT

check_system() {
    # Absolute paths: /usr/sbin can be missing from PATH in ssh or minimal shells.
    [[ "$(uname -s)" == "Darwin" ]] || die "PicoFrame runs on macOS only."
    # uname -m says x86_64 under Rosetta, so ask the kernel.
    [[ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || true)" == "1" ]] || die "PicoFrame needs a Mac with Apple Silicon."
    local version
    version="$(/usr/bin/sw_vers -productVersion)"
    [[ "${version%%.*}" -ge 14 ]] || die "PicoFrame needs macOS 14 or newer. This Mac has $version."
}

find_app_dir() {
    if [[ -n "${PICOFRAME_APP_DIR:-}" ]]; then
        say "$PICOFRAME_APP_DIR"
    elif [[ -w /Applications ]]; then
        say "/Applications"
    else
        say "$HOME/Applications"
    fi
}

find_bin_dir() {
    if [[ -n "${PICOFRAME_BIN_DIR:-}" ]]; then
        say "$PICOFRAME_BIN_DIR"
        return
    fi
    local dir
    for dir in /usr/local/bin /opt/homebrew/bin "$HOME/.local/bin"; do
        if [[ -d "$dir" && -w "$dir" && ":$PATH:" == *":$dir:"* ]]; then
            say "$dir"
            return
        fi
    done
    say "$HOME/.local/bin"
}

fetch() { curl -fsSL --retry 3 --connect-timeout 15 -o "$2" "$1" || die "Could not download $1"; }

install_app() {
    check_system
    local app_dir bin_dir app link base asset="" name expected actual updated=0
    app_dir="$(find_app_dir)"
    bin_dir="$(find_bin_dir)"
    app="$app_dir/PicoFrame.app"
    link="$bin_dir/picoframe"

    if [[ -n "${PICOFRAME_BASE_URL:-}" ]]; then
        base="$PICOFRAME_BASE_URL"
    elif [[ -n "${PICOFRAME_VERSION:-}" ]]; then
        base="$REPO_URL/releases/download/v${PICOFRAME_VERSION#v}"
    else
        base="$REPO_URL/releases/latest/download"
    fi

    mkdir -p "$app_dir" "$bin_dir"
    # Same volume as the target, so the final step is a quick rename.
    STAGE="$(mktemp -d "$app_dir/.picoframe-install.XXXXXX")"

    say "Downloading PicoFrame..."
    fetch "$base/SHA256SUMS.txt" "$STAGE/SHA256SUMS.txt"
    # Releases up to v0.1.6 have a .tar.gz archive, newer ones a smaller .tar.xz.
    for name in PicoFrame-macos-arm64.tar.xz PicoFrame-macos-arm64.tar.gz; do
        expected="$(awk -v f="$name" '$2 == f || $2 == "*" f { print $1; exit }' "$STAGE/SHA256SUMS.txt")"
        if [[ -n "$expected" ]]; then
            asset="$name"
            break
        fi
    done
    [[ -n "$asset" ]] || die "SHA256SUMS.txt has no entry for PicoFrame-macos-arm64."
    fetch "$base/$asset" "$STAGE/$asset"
    actual="$(shasum -a 256 "$STAGE/$asset" | awk '{ print $1 }')"
    [[ "$expected" == "$actual" ]] || die "Checksum does not match. Nothing was installed."

    mkdir "$STAGE/new"
    tar -xf "$STAGE/$asset" -C "$STAGE/new"
    [[ -x "$STAGE/new/PicoFrame.app/Contents/MacOS/picoframe" ]] || die "The archive has no PicoFrame.app."
    codesign --verify --deep --strict "$STAGE/new/PicoFrame.app" 2>/dev/null || die "The app signature is damaged. Nothing was installed."

    if [[ -e "$app" ]]; then
        updated=1
        mv "$app" "$STAGE/old.app"
    fi
    if ! mv "$STAGE/new/PicoFrame.app" "$app"; then
        if [[ "$updated" == 1 ]]; then mv "$STAGE/old.app" "$app"; fi
        die "Could not write to $app_dir."
    fi

    say "Installed $("$app/Contents/MacOS/picoframe" --version) in $app"

    if [[ -e "$link" && ! -L "$link" ]]; then
        say "Note: $link already exists and is not a link, so it was left as is."
    else
        ln -sfn "$app/Contents/MacOS/picoframe" "$link"
        say "Command: $link"
    fi

    say ""
    if [[ "$updated" == 1 ]]; then
        say "If PicoFrame is running, restart it to use the new version."
        say "macOS may ask for Screen Recording and Accessibility again after an update."
    else
        say "On the Mac you want to control, run:"
        say "  picoframe start --direct"
        say "Then allow Screen Recording and Accessibility in System Settings > Privacy & Security."
    fi
    if [[ ":$PATH:" != *":$bin_dir:"* ]]; then
        say ""
        say "$bin_dir is not in your PATH. Add it with:"
        say "  echo 'export PATH=\"$bin_dir:\$PATH\"' >> ~/.zshrc && exec zsh"
    fi
}

uninstall_app() {
    local app_dir bin_dir app link target plist found=0
    app_dir="$(find_app_dir)"
    bin_dir="$(find_bin_dir)"
    app="$app_dir/PicoFrame.app"
    link="$bin_dir/picoframe"

    # Remove the background service only if it starts this copy.
    for plist in "$HOME"/Library/LaunchAgents/*picoframe*.plist; do
        if [[ -f "$plist" ]] && grep -qF "$app/" "$plist"; then
            "$app/Contents/MacOS/picoframe" uninstall-service || true
        fi
    done
    if [[ -L "$link" ]]; then
        target="$(readlink "$link")"
        if [[ "$target" == "$app/Contents/MacOS/picoframe" ]]; then
            rm "$link"
            found=1
        fi
    fi
    if [[ -d "$app" ]]; then
        rm -rf "$app"
        found=1
    fi
    if [[ "$found" == 1 ]]; then say "PicoFrame was removed."; else say "PicoFrame was not found in $app_dir."; fi
}

main() {
    case "${1:-}" in
        "") install_app ;;
        --uninstall) uninstall_app ;;
        *) die "Unknown option: $1. Use --uninstall or no options." ;;
    esac
}

# Keep this last: a partly downloaded script must not run anything.
main "$@"
