#!/usr/bin/env bash
# Builds the Mac's app (the full edition, Apple silicon) and puts it into a disk image: OUT/Indium-VERSION-macos-arm64.dmg.
#
#   scripts/build-dmg.sh [OUT]     (default: dist)
#
#   IDENTITY   the certificate to sign with, by its hash or name. Default: the "Developer ID Application" of the keychain, which
#              other people's Macs want. TEST=1 takes a development certificate where there is none; the file is then called -test
#   NOTARY     a keychain profile of notarytool (xcrun notarytool store-credentials): Apple looks through the image, and its answer is
#              put in. Without it the image is signed, but macOS does not open the app on other Macs
#   NOTARY_KEY, NOTARY_KEY_ID, NOTARY_ISSUER   instead of NOTARY: a key of App Store Connect (its .p8 file) and its two ids
#   DERIVED    Xcode's build folder (default: Vendor/scratch/dd-dmg)
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-dist}"; mkdir -p "$out"; out="$(cd "$out" && pwd)"; derived="${DERIVED:-$PWD/Vendor/scratch/dd-dmg}"
credentials=()
if [[ -n "${NOTARY:-}" ]]; then credentials=(--keychain-profile "$NOTARY")
elif [[ -n "${NOTARY_KEY:-}" ]]; then credentials=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER"); fi
version="$(sed -n 's/^ *MARKETING_VERSION: "\(.*\)"$/\1/p' project.yml | head -1)"; name="Indium-$version-macos-arm64"
identities="$(security find-identity -v -p codesigning)"; stamp=--timestamp
IDENTITY="${IDENTITY:-$(sed -n 's/.*) \([0-9A-F]*\) "Developer ID Application.*/\1/p' <<< "$identities" | head -1)}"
if [[ -z "$IDENTITY" ]]; then
    [[ -n "${TEST:-}" ]] || { echo "no Developer ID Application certificate in the keychain (TEST=1: an image for this Mac only)"; exit 1; }
    IDENTITY="$(sed -n 's/.*) \([0-9A-F]\{40\}\) .*/\1/p' <<< "$identities" | head -1)"; name+="-test"; stamp=--timestamp=none
    [[ -n "$IDENTITY" ]] || { echo "no certificate at all in the keychain"; exit 1; }
fi
work="$(mktemp -d "${TMPDIR:-/tmp}/indium-dmg.XXXXXX")"; trap 'rm -rf "${work:?}"' EXIT

xcodegen generate > /dev/null
# (Without the base entitlements: with get-task-allow, which is for debuggers, Apple sends it back.)
if ! xcodebuild -project Indium.xcodeproj -scheme Indium-Mac-Full -configuration Release -destination 'generic/platform=macOS' -derivedDataPath "$derived" \
    ARCHS=arm64 CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$IDENTITY" CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO "OTHER_CODE_SIGN_FLAGS=$stamp" build > "$work/log" 2>&1; then
    grep -E 'error:|BUILD FAILED' "$work/log" | sort -u | head -20; exit 1
fi
mkdir "$work/image"; ditto "$derived/Build/Products/Release/Indium.app" "$work/image/Indium.app"; ln -s /Applications "$work/image/Applications"
app="$work/image/Indium.app"

# All that is in it: signed by the same, with the hardened runtime, and nothing for debuggers.
codesign --verify --deep --strict "$app"
while IFS= read -r -d '' file; do
    file -b "$file" | grep -q Mach-O || continue
    about="$(codesign -dv "$file" 2>&1)"
    grep -q 'flags=.*runtime' <<< "$about" || { echo "without the hardened runtime: ${file#"$work/image/"}"; exit 1; }
    ! codesign -d --entitlements - --xml "$file" 2> /dev/null | grep -q get-task-allow || { echo "for debuggers: ${file#"$work/image/"}"; exit 1; }
done < <(find "$app" -type f \( -perm -u+x -o -name '*.dylib' \) -print0)

rm -f "$out/$name.dmg"
hdiutil create -quiet -volname Indium -fs APFS -format ULFO -srcfolder "$work/image" "$out/$name.dmg"
codesign --sign "$IDENTITY" "$stamp" "$out/$name.dmg"
if (( ${#credentials[@]} )); then
    xcrun notarytool submit "$out/$name.dmg" "${credentials[@]}" --wait | tee "$work/answer"
    if ! grep -q 'status: Accepted' "$work/answer"; then
        xcrun notarytool log "$(sed -n 's/^ *id: //p' "$work/answer" | head -1)" "${credentials[@]}"; exit 1
    fi
    xcrun stapler staple -q "$out/$name.dmg"; spctl --assess --type open --context context:primary-signature "$out/$name.dmg" && echo "notarized"
else
    echo "not notarized (neither NOTARY nor NOTARY_KEY is set)"
fi
ls -la "$out/$name.dmg" | awk '{print $5, $9}'
