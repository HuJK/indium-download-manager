#!/usr/bin/env bash
# Builds the app of the iPhone and iPad (the full edition) and packs it unsigned, for AltStore and all who sign it themselves:
# OUT/Indium-VERSION-ios.ipa.
#
#   scripts/build-ipa.sh [OUT]     (default: dist)
#
#   DERIVED    Xcode's build folder (default: Vendor/scratch/dd-release)
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-dist}"; mkdir -p "$out"; out="$(cd "$out" && pwd)"; derived="${DERIVED:-$PWD/Vendor/scratch/dd-release}"
version="$(sed -n 's/^ *MARKETING_VERSION: "\(.*\)"$/\1/p' project.yml | head -1)"; file="$out/Indium-$version-ios.ipa"
work="$(mktemp -d "${TMPDIR:-/tmp}/indium-ipa.XXXXXX")"; trap 'rm -rf "${work:?}"' EXIT

xcodegen generate > /dev/null
if ! xcodebuild -project Indium.xcodeproj -scheme Indium-Full -configuration Release -destination 'generic/platform=iOS' -derivedDataPath "$derived" \
    CODE_SIGNING_ALLOWED=NO build > "$work/log" 2>&1; then
    grep -E 'error:|BUILD FAILED' "$work/log" | sort -u | head -20; exit 1
fi
mkdir "$work/Payload"; ditto "$derived/Build/Products/Release-iphoneos/Indium.app" "$work/Payload/Indium.app"
app="$work/Payload/Indium.app"

# Nobody's certificate and nobody's devices.
while IFS= read -r -d '' one; do
    # (What the linker itself puts on a library names nobody.)
    ! codesign -dvv "$one" 2>&1 | grep -qE '^Authority=|^TeamIdentifier=[^n]' || { echo "signed: ${one#"$work/Payload/"}"; exit 1; }
done < <(find "$app" \( -name '*.app' -o -name '*.appex' -o -name '*.framework' \) -print0)
found="$(find "$app" -name embedded.mobileprovision)"; [[ -z "$found" ]] || { echo "left over: $found"; exit 1; }
rm -f "$file"; (cd "$work" && zip -qryX "$file" Payload)

ls -la "$file" | awk '{print $5, $9}'
# What a store has to say about it (AltStore: appPermissions, versions).
echo "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist") $version ($(plutil -extract CFBundleVersion raw "$app/Info.plist")), iOS $(plutil -extract MinimumOSVersion raw "$app/Info.plist")"
plutil -p "$app/Info.plist" | grep UsageDescription || true
