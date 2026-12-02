#!/bin/bash
set -euo pipefail

if [[ $# -ne 3 ]]; then
    printf 'Usage: %s SPARKLE_TOOL_DIRECTORY PaperCompanion-VERSION-macOS.zip OUTPUT_DIRECTORY\n' "$0" >&2
    exit 2
fi

account=io.yiban.papercompanion.updates
repository=https://github.com/JavisOS/papercompanion
feed_url="$repository/releases/latest/download/appcast.xml"
tools="$1"
if [[ -d "$tools/bin" ]]; then tools="$tools/bin"; fi
generator="$tools/generate_appcast"
key_tool="$tools/generate_keys"
scripts="$(cd -- "$(dirname "$0")" && pwd -P)"
archive="$2"
archive_name="${archive##*/}"
for tool in "$generator" "$key_tool"; do
    [[ -x "$tool" ]] || { printf 'Missing Sparkle tool: %s\n' "$tool" >&2; exit 1; }
done
[[ -f "$archive" && "$archive_name" =~ ^PaperCompanion-[0-9]+\.[0-9]+\.[0-9]+-macOS\.zip$ ]] || {
    printf 'Expected a ZIP named PaperCompanion-VERSION-macOS.zip.\n' >&2
    exit 1
}

/bin/mkdir -p -- "$3"
output="$(cd -- "$3" && pwd -P)"
destination="$output/appcast.xml"
[[ ! -e "$destination" && ! -L "$destination" ]] || {
    printf 'An appcast already exists at %s. Choose another output directory.\n' "$destination" >&2
    exit 1
}
stage="$(/usr/bin/mktemp -d "$output/.prepare-update.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
/bin/mkdir "$stage/archives"
staged_archive="$stage/archives/$archive_name"
/bin/cp -- "$archive" "$staged_archive"

metadata="$(/usr/bin/python3 - "$staged_archive" "$feed_url" <<'PY'
import base64
import plistlib
import re
import sys
import zipfile
from pathlib import Path

archive, feed_url = sys.argv[1:]
with zipfile.ZipFile(archive) as zipped:
    plists = [name for name in zipped.namelist()
              if name.count("/") == 2 and name.endswith(".app/Contents/Info.plist")]
    if len(plists) != 1:
        sys.exit("The ZIP must contain one app bundle.")
    info = plistlib.loads(zipped.read(plists[0]))

version = info.get("CFBundleShortVersionString")
build = info.get("CFBundleVersion")
public_key = info.get("SUPublicEDKey")
if info.get("CFBundleIdentifier") != "io.yiban.papercompanion" or info.get("SUFeedURL") != feed_url:
    sys.exit("The app bundle does not target the official PaperCompanion update feed.")
if info.get("SURequireSignedFeed") is not True or info.get("SUVerifyUpdateBeforeExtraction") is not True:
    sys.exit("The application must require signatures for its feed and update archives.")
if not isinstance(version, str) or Path(archive).name != f"PaperCompanion-{version}-macOS.zip":
    sys.exit("The version in the ZIP filename does not match the app.")
if not isinstance(build, str) or not re.fullmatch(r"[1-9][0-9]*", build):
    sys.exit("The app must have a positive integer CFBundleVersion.")
if not isinstance(public_key, str) or len(base64.b64decode(public_key, validate=True)) != 32:
    sys.exit("The app must contain a valid Ed25519 public key.")

print(version, build, public_key, sep="\t")
PY
)"
IFS=$'\t' read -r version build public_key <<< "$metadata"
[[ "$("$key_tool" --account "$account" -p)" == "$public_key" ]] || {
    printf 'The app public key does not match the release account in Keychain.\n' >&2
    exit 1
}

asset_prefix="$repository/releases/download/v$version/"
feed="$stage/appcast.xml"
"$generator" --account "$account" --maximum-deltas 0 --download-url-prefix "$asset_prefix" \
    --link "$repository/releases/tag/v$version" -o "$feed" "$stage/archives"

signature="$(/usr/bin/python3 - "$feed" "$asset_prefix$archive_name" "$version" "$build" "$staged_archive" <<'PY'
import base64
import os
import sys
import xml.etree.ElementTree as ET

feed, expected_url, version, build, archive = sys.argv[1:]
ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
items = ET.parse(feed).findall("./channel/item")
if len(items) != 1:
    sys.exit("The appcast must contain exactly one update.")
item = items[0]
enclosures = item.findall("enclosure")
if len(enclosures) != 1 or item.findtext(ns + "version") != build or item.findtext(ns + "shortVersionString") != version:
    sys.exit("The appcast does not describe the expected app version and build.")
enclosure = enclosures[0]
if enclosure.get("url") != expected_url or enclosure.get("length") != str(os.path.getsize(archive)):
    sys.exit("The appcast does not reference the expected GitHub Release ZIP.")
signature = enclosure.get(ns + "edSignature")
if not signature or len(base64.b64decode(signature, validate=True)) != 64:
    sys.exit("The appcast must include an Ed25519 signature for the ZIP.")
print(signature)
PY
)"
xcrun swift -module-cache-path "$stage/module-cache" "$scripts/verify-update.swift" \
    "$public_key" "$feed" "$staged_archive" "$signature"
/usr/bin/cmp -- "$archive" "$staged_archive"
/usr/bin/python3 -c 'import os,sys; os.link(sys.argv[1],sys.argv[2])' "$feed" "$destination"
printf 'Draft GitHub Release: v%s (build %s)\n' "$version" "$build"
printf 'Attach %s and %s before publishing.\n' "$archive" "$destination"
/usr/bin/shasum -a 256 -- "$archive"
