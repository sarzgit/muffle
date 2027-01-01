#!/bin/sh
# Builds an Apple Silicon (arm64, macOS 15+) Muffle.app and packs it into a disk image for release:
# build/Muffle-<version>.dmg, holding Muffle.app and a shortcut to Applications to drag it onto.
#
# Usage: scripts/package-release.sh [--variant swiftui|bloodui]
#
# When the app is Developer ID signed, the app and then the disk image are notarized and stapled.
# Notarization uses a notarytool keychain profile (default "muffle-notary"), created once with:
#   xcrun notarytool store-credentials muffle-notary --apple-id <email> --team-id <team> --password <app-specific>
set -eu

cd "$(dirname "$0")/.."
variant=bloodui
while [ "$#" -gt 0 ]; do
    case "$1" in
        --variant)
            shift
            [ "$#" -gt 0 ] || { echo "missing value for --variant" >&2; exit 2; }
            variant="$1"
            ;;
        --variant=*) variant="${1#--variant=}" ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

scripts/build-app.sh --variant "$variant"

app=build/Muffle.app
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
min_system=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" Resources/Info.plist)

for binary in "$app"/Contents/MacOS/*; do
    archs=$(lipo -archs "$binary")
    if [ "$archs" != "arm64" ]; then
        echo "$binary must be single-slice arm64: got $archs" >&2
        exit 1
    fi
    info=$(vtool -show-build "$binary")
    if ! printf '%s\n' "$info" | grep -Eq '^[[:space:]]*platform MACOS$' \
        || ! printf '%s\n' "$info" | grep -Eq '^[[:space:]]*minos 15\.0(\.0)?[[:space:]]*$'; then
        echo "$binary missing exact platform MACOS / minos 15.0" >&2
        exit 1
    fi
done

if [ -f "$app/Contents/Frameworks/libMuffleHost.dylib" ]; then
    archs=$(lipo -archs "$app/Contents/Frameworks/libMuffleHost.dylib")
    if [ "$archs" != "arm64" ]; then
        echo "libMuffleHost.dylib must be single-slice arm64: got $archs" >&2
        exit 1
    fi
    info=$(vtool -show-build "$app/Contents/Frameworks/libMuffleHost.dylib")
    if ! printf '%s\n' "$info" | grep -Eq '^[[:space:]]*platform MACOS$' \
        || ! printf '%s\n' "$info" | grep -Eq '^[[:space:]]*minos 15\.0(\.0)?[[:space:]]*$'; then
        echo "libMuffleHost.dylib missing exact platform MACOS / minos 15.0" >&2
        exit 1
    fi
fi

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
    # The ticket is added after signing. Other accounts must be able to read it.
    (umask 022; xcrun stapler staple "$app")
    ticket="$app/Contents/CodeResources"
    if [ ! -f "$ticket" ] || [ -L "$ticket" ]; then
        echo "Missing or invalid stapled app ticket." >&2
        exit 1
    fi
    chmod 0644 "$ticket"
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=2 "$app"
else
    echo "Not Developer ID signed: skipping notarization"
fi

dmg="build/Muffle-$version.dmg"
rm -f "$dmg"
if [ -x build/.dmgvenv/bin/dmgbuild ]; then
    build/.dmgvenv/bin/dmgbuild -s scripts/dmg-settings.py -D app="$app" \
        -D background=Resources/dmg-background.tiff "Muffle" "$dmg" >/dev/null
else
    temp=$(mktemp -d)
    trap 'rm -rf "$temp"' EXIT
    staging="$temp/Muffle"
    # Only the image root is shared. mktemp keeps its parent private.
    mkdir -m 0755 "$staging"
    ditto "$app" "$staging/Muffle.app"
    ln -s /Applications "$staging/Applications"
    hdiutil create -volname "Muffle" -srcfolder "$staging" -fs HFS+ -format UDZO -ov "$dmg" >/dev/null
fi

if [ -n "$identity" ]; then
    codesign --force --sign "$identity" --timestamp "$dmg"
    notarize "$dmg"
    xcrun stapler staple "$dmg"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"

    sparkle_bin=.build/artifacts/sparkle/Sparkle/bin
    trusted=$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$app/Contents/Info.plist")
    if [ "$("$sparkle_bin/generate_keys" --account muffle -p)" != "$trusted" ]; then
        echo "The keychain's Sparkle key (account muffle) doesn't match SUPublicEDKey in the app." >&2
        exit 1
    fi
    build=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" Resources/Info.plist)
    signature=$("$sparkle_bin/sign_update" --account muffle "$dmg")
    python3 scripts/update-appcast.py "$version" "$build" "$dmg" "$signature" \
        --min-system "$min_system" --hardware-req arm64
    "$sparkle_bin/sign_update" --account muffle appcast.xml
    "$sparkle_bin/sign_update" --account muffle --verify appcast.xml
fi
shasum -a 256 "$dmg"
