#!/bin/bash
set -euo pipefail

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    printf 'Usage: %s [output-directory]\n' "$0"
    exit 0
fi
if [[ $# -gt 1 ]]; then
    printf 'Usage: %s [output-directory]\n' "$0" >&2
    exit 2
fi

project="$(cd "$(dirname "$0")" && pwd)"
output="${1:-"$project/dist"}"
mkdir -p "$output"
output="$(cd "$output" && pwd)"
app_name="纸间.app"
final="$output/$app_name"
if [[ -e "$final" || -L "$final" ]]; then
    printf 'Choose an output directory that does not already contain %s.\n' "$app_name" >&2
    exit 1
fi

stage="$(mktemp -d "$output/.papercompanion-build.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
bundle="$stage/$app_name"
resources="$bundle/Contents/Resources"
mkdir -p "$bundle/Contents/MacOS" "$resources" "$stage/module-cache"
export CLANG_MODULE_CACHE_PATH="$stage/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$stage/module-cache"
source "$project/sparkle-build.sh"
sparkle="$stage/sparkle"
prepare_sparkle "$sparkle"

# Swift Build can record the deployment target as the SDK, which opts the
# entire app into legacy AppKit controls even when compiled with a new SDK.
macos_sdk="$(xcrun --sdk macosx --show-sdk-version)"
macos_min=15.0

build_architecture() (
    local architecture="$1"
    local options=(
        --package-path "$project" --scratch-path "$stage/swiftpm-$architecture"
        --cache-path "$stage/swiftpm-cache" --config-path "$stage/swiftpm-config"
        --security-path "$stage/swiftpm-security" --manifest-cache local
        --triple "$architecture-apple-macos$macos_min" --configuration release --product PaperCompanion
        -debug-info-format none --jobs 4
        -Xswiftc -F -Xswiftc "$sparkle"
        -Xlinker -platform_version -Xlinker macos -Xlinker "$macos_min" -Xlinker "$macos_sdk"
        -Xlinker -F -Xlinker "$sparkle"
        -Xlinker -rpath -Xlinker '@executable_path/../Frameworks'
    )
    if [[ "${PAPERCOMPANION_SWIFTPM_NO_SANDBOX:-0}" == 1 ]]; then
        options+=(--disable-sandbox)
    fi
    xcrun swift build "${options[@]}" >&2
    local executables
    executables="$(xcrun swift build "${options[@]}" --show-bin-path)"
    cp "$executables/PaperCompanion" "$stage/PaperCompanion.$architecture"
    if [[ "$architecture" == arm64 ]]; then
        ditto "$executables/SwiftMath_SwiftMath.bundle" "$resources/SwiftMath_SwiftMath.bundle"
    fi
)

build_architecture arm64 &
arm_pid=$!
build_architecture x86_64 &
intel_pid=$!
result=0
wait "$arm_pid" || result=$?
wait "$intel_pid" || result=$?
if [[ "$result" != 0 ]]; then exit "$result"; fi

xcrun lipo -create "$stage/PaperCompanion.arm64" "$stage/PaperCompanion.x86_64" -output "$bundle/Contents/MacOS/PaperCompanion"
cp "$project/Info.plist" "$bundle/Contents/Info.plist"
cp "$project/Resources/PaperCompanion.icns" "$project/THIRD-PARTY-NOTICES.txt" "$resources/"
ditto "$project/Resources/Help" "$resources/Help"
cp "$project/LICENSE" "$resources/LICENSE.txt"
cp "$project/Vendor/SwiftMath/LICENSE" "$resources/SwiftMath-LICENSE.txt"
embed_sparkle "$sparkle" "$bundle"
identifier="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$bundle/Contents/Info.plist")"
xattr -cr "$bundle"
codesign --force --sign - --identifier "$identifier" "$bundle"
codesign --verify --deep --strict "$bundle"
mv -n "$bundle" "$output/"
if [[ -d "$bundle" ]]; then
    printf 'The output already contains %s.\n' "$app_name" >&2
    exit 1
fi
printf '%s\n' "$final"
