#!/bin/bash
set -euo pipefail

fail() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

uuids() {
    /usr/bin/xcrun dwarfdump --uuid "$1" | /usr/bin/awk '$1 == "UUID:" { print $2 }'
}

verify_dsym() {
    local framework=$1 dsym=$2
    local binary="$frameworks/$framework.framework/$framework"
    local dwarf="$dsym/Contents/Resources/DWARF/$framework"
    local expected actual uuid
    [[ -f "$binary" ]] || fail "Missing framework binary: $binary"
    [[ -s "$dwarf" ]] || fail "Missing $framework debug symbols: $dsym"
    expected=$(uuids "$binary")
    actual=$(uuids "$dwarf")
    [[ -n "$expected" && -n "$actual" ]] || fail "Could not read $framework build UUIDs"
    while IFS= read -r uuid; do
        /usr/bin/grep -Fxq "$uuid" <<< "$actual" || fail "$dsym is missing the $framework UUID $uuid"
    done <<< "$expected"
}

has_checksum() {
    [[ -f "$1" ]] && printf '%s  %s\n' "$2" "$1" | /usr/bin/shasum -a 256 -c --status
}

install_webrtc_dsym() (
    # Keep the asset and SHA-256 in sync with the WebRTC version in project.yml.
    local asset=WebRTC-M154-dSYM.zip
    local url="https://github.com/stasel/WebRTC/releases/download/154.0.0/$asset"
    local sha256=e7a2322bf03020da703336b597aaa172cd8029acaa5588e8f6916d4e22a3afdb
    local cache="${REPOPROMPT_DSYM_CACHE_DIR:-$HOME/Library/Caches/RepoPromptRemote/Symbols}"
    local zip="$cache/$asset"
    local device_dsym=WebRTC-ios-arm64.dSYM

    /bin/mkdir -p "$cache"
    local scratch
    scratch=$(/usr/bin/mktemp -d "$cache/.WebRTC.XXXXXX")
    trap '/bin/rm -rf "$scratch"' EXIT
    if ! has_checksum "$zip" "$sha256"; then
        printf 'Downloading WebRTC debug symbols from %s\n' "$url"
        /usr/bin/curl --fail --location --silent --show-error --retry 3 --connect-timeout 20 \
            --max-time 600 --output "$scratch/$asset" "$url" || fail "Could not download $asset"
        has_checksum "$scratch/$asset" "$sha256" || fail "Checksum mismatch for $asset"
        /bin/mv -f "$scratch/$asset" "$zip"
    fi

    /usr/bin/unzip -q "$zip" "$device_dsym/*" -d "$scratch"
    verify_dsym WebRTC "$scratch/$device_dsym"
    /usr/bin/ditto "$scratch/$device_dsym" "$webrtc_dsym"
)

if [[ $# -eq 0 ]]; then
    frameworks=${BUILT_PRODUCTS_DIR:?Run from the Xcode archive build phase}
    webrtc_dsym="${DWARF_DSYM_FOLDER_PATH:?Missing Xcode dSYM output directory}/WebRTC.framework.dSYM"
    verify_dsym Sentry "$frameworks/Sentry.framework.dSYM"
    install_webrtc_dsym
elif [[ $# -eq 2 && "$1" == --verify && -n "$2" ]]; then
    frameworks="$2/Products/Applications/RepoPromptRemote.app/Frameworks"
    verify_dsym Sentry "$2/dSYMs/Sentry.framework.dSYM"
    verify_dsym WebRTC "$2/dSYMs/WebRTC.framework.dSYM"
    printf 'Verified Sentry and WebRTC debug symbols in %s\n' "$2"
else
    fail "Usage: $0 [--verify <archive-path>]"
fi
