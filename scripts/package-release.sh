#!/bin/sh
# Builds a universal Muffle.app and packs it into a disk image for a GitHub release:
# build/Muffle-<version>.dmg, holding Muffle.app and a shortcut to Applications to drag it onto.
#
# Release order:
# 1. Push the release commit to main and wait until CI is green on that exact commit.
# 2. Run this script to build, sign, notarize, and package the universal DMG.
# 3. Publish the GitHub release on that tested commit with the DMG attached.
# 4. Commit and push the updated appcast.xml, then update the Homebrew tap with the matching
#    version and SHA-256.
# Give each release time to settle before cutting another one unless fixing an urgent bug.
#
# When the app is Developer ID signed, the app and then the disk image are notarized and stapled.
# Notarization uses a notarytool keychain profile (default "muffle-notary"), created once with:
#   xcrun notarytool store-credentials muffle-notary --apple-id <email> --team-id <team> --password <app-specific>
set -eu

cd "$(dirname "$0")/.."
scripts/build-app.sh --universal

app=build/Muffle.app
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
for binary in "$app"/Contents/MacOS/*; do
    archs=$(lipo -archs "$binary")
    case "$archs" in
        *arm64*x86_64* | *x86_64*arm64*) ;;
        *) echo "$binary is not universal: $archs" >&2; exit 1 ;;
    esac
done

signature=$(codesign -dvv "$app" 2>&1)
identity=$(printf '%s\n' "$signature" | sed -n 's/^Authority=\(Developer ID Application: .*\)$/\1/p' | head -n 1)
if [ "${MUFFLE_ADHOC:-0}" = 1 ]; then
    if [ -n "$identity" ] || ! printf '%s\n' "$signature" | grep -qx 'Signature=adhoc'; then
        echo "Expected an ad-hoc signature for a test image." >&2
        exit 1
    fi
elif [ -z "$identity" ]; then
    echo "No Developer ID signature: refusing to make a release. Set MUFFLE_ADHOC=1 for a test image." >&2
    exit 1
fi
profile=${MUFFLE_NOTARY_PROFILE:-muffle-notary}

notarize() {
    echo "Notarizing $1 with profile $profile (usually a few minutes)"
    xcrun notarytool submit "$1" --keychain-profile "$profile" --wait
}

if [ -n "$identity" ]; then
    # Notarize the app itself first, so it carries its own ticket once copied out of the disk image.
    upload="build/Muffle-$version-notarize.zip"
    rm -f "$upload"
    # ditto keeps the bundle's signature and metadata intact; plain zip can break them.
    ditto -c -k --keepParent "$app" "$upload"
    notarize "$upload"
    rm -f "$upload"
    xcrun stapler staple "$app"
    spctl --assess --type execute --verbose=2 "$app"
else
    echo "Not Developer ID signed: skipping notarization"
fi

# The disk image: Muffle.app next to a link to /Applications, over a background with an arrow.
# The styled layout needs dmgbuild (MIT, Python), kept in build/.dmgvenv:
#   python3 -m venv build/.dmgvenv && build/.dmgvenv/bin/pip install dmgbuild
# Without it (as in CI) the image is plain: the same two items, default window.
dmg="build/Muffle-$version.dmg"
rm -f "$dmg"
if [ -x build/.dmgvenv/bin/dmgbuild ]; then
    build/.dmgvenv/bin/dmgbuild -s scripts/dmg-settings.py -D app="$app" \
        -D background=Resources/dmg-background.tiff "Muffle" "$dmg" >/dev/null
else
    temp=$(mktemp -d)
    trap 'rm -rf "$temp"' EXIT
    staging="$temp/Muffle"
    mkdir -p "$staging"
    ditto "$app" "$staging/Muffle.app"
    ln -s /Applications "$staging/Applications"
    hdiutil create -volname "Muffle" -srcfolder "$staging" -fs HFS+ -format UDZO -ov "$dmg" >/dev/null
fi

if [ -n "$identity" ]; then
    codesign --force --sign "$identity" --timestamp "$dmg"
    notarize "$dmg"
    xcrun stapler staple "$dmg"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"

    # Sign the disk image for Sparkle with the update key in the keychain (account "muffle", made
    # once with Sparkle's generate_keys) and list it in appcast.xml. Commit and push appcast.xml
    # after the GitHub release is published, so the feed never points at a missing download.
    sparkle_bin=.build/artifacts/sparkle/Sparkle/bin
    # The key in the keychain must be the one the app trusts, or every client would refuse the update.
    trusted=$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$app/Contents/Info.plist")
    if [ "$("$sparkle_bin/generate_keys" --account muffle -p)" != "$trusted" ]; then
        echo "The keychain's Sparkle key (account muffle) doesn't match SUPublicEDKey in the app." >&2
        exit 1
    fi
    build=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" Resources/Info.plist)
    signature=$("$sparkle_bin/sign_update" --account muffle "$dmg")
    python3 scripts/update-appcast.py "$version" "$build" "$dmg" "$signature"
    # The app requires a signed feed (SURequireSignedFeed): sign appcast.xml and check it.
    "$sparkle_bin/sign_update" --account muffle appcast.xml
    "$sparkle_bin/sign_update" --account muffle --verify appcast.xml
fi
shasum -a 256 "$dmg"
