#!/bin/bash

prepare_sparkle() {
    local destination="$1"
    local version="2.10.1"
    local expected="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
    local archive="${PAPERCOMPANION_SPARKLE_ARCHIVE:-}"
    local checksum architectures
    mkdir -p "$destination"
    if [[ -z "$archive" ]]; then
        archive="$destination/Sparkle-$version.tar.xz"
        /usr/bin/curl --fail --silent --show-error --location \
            --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 90 \
            "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" \
            --output "$archive"
    fi
    checksum="$(/usr/bin/shasum -a 256 < "$archive")"
    if [[ "${checksum%% *}" != "$expected" ]]; then
        printf 'Sparkle %s archive SHA-256 does not match.\n' "$version" >&2
        return 1
    fi
    /usr/bin/tar -xf "$archive" -C "$destination" Sparkle.framework LICENSE
    architectures=" $(xcrun lipo -archs "$destination/Sparkle.framework/Sparkle") "
    if [[ "$architectures" != *" arm64 "* || "$architectures" != *" x86_64 "* ]]; then
        printf 'Sparkle framework must contain both arm64 and x86_64.\n' >&2
        return 1
    fi
    /usr/bin/codesign --verify --deep --strict "$destination/Sparkle.framework"
}

embed_sparkle() {
    local source="$1"
    local bundle="$2"
    mkdir -p "$bundle/Contents/Frameworks"
    /usr/bin/ditto "$source/Sparkle.framework" "$bundle/Contents/Frameworks/Sparkle.framework"
    /bin/cp "$source/LICENSE" "$bundle/Contents/Resources/Sparkle-LICENSE.txt"
}
