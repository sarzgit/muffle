#!/bin/sh
# Builds Muffle.app (menu bar app + muffle CLI) into ./build and signs it.
# Usage: scripts/build-app.sh [--debug] [--universal]
#   --universal  Apple Silicon + Intel, as published in releases
set -eu

cd "$(dirname "$0")/.."
config=release
arch=""
for flag in "$@"; do
    case "$flag" in
        --debug) config=debug ;;
        --universal) arch="--arch arm64 --arch x86_64" ;;
        *) echo "unknown option: $flag" >&2; exit 2 ;;
    esac
done

# $arch is intentionally unquoted: it is either empty or two flag pairs.
swift build -c "$config" $arch
bin=$(swift build -c "$config" $arch --show-bin-path)

app=build/Muffle.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp LICENSE "$app/Contents/Resources/"
cp Resources/ThirdPartyNotices.txt "$app/Contents/Resources/ThirdPartyNotices.txt"
cp "$bin/MuffleApp" "$app/Contents/MacOS/MuffleApp"
# The CLI lives inside the bundle; symlink it onto your PATH if you want it.
cp "$bin/muffle" "$app/Contents/MacOS/muffle"

# Sparkle (automatic updates) loads from Contents/Frameworks. Drop the build machine's absolute
# library paths from the app binary; only @-relative paths and the system Swift runtime remain.
mkdir -p "$app/Contents/Frameworks"
ditto "$bin/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
# (A universal binary lists each path once per architecture; delete_rpath removes it from both.)
for binary in "$app/Contents/MacOS/MuffleApp" "$app/Contents/MacOS/muffle"; do
    load_commands=$(otool -l "$binary")
    printf '%s\n' "$load_commands" | awk '/cmd LC_RPATH$/{getline; getline; print}' \
        | sed -e 's/^ *path //' -e 's/ (offset [0-9]*)$//' | sort -u | while IFS= read -r path; do
        case "$path" in
            @executable_path/../Frameworks|/usr/lib/swift) ;;
            *) install_name_tool -delete_rpath "$path" "$binary" ;;
        esac
    done
done

# Other accounts on a shared Mac also need read and executable access.
chmod -R a+rX,go-w "$app"
# codesign creates fresh signature files after the permission pass.
umask 022

# Test builds must never look up or use a release certificate, even on a configured Mac.
if [ "${MUFFLE_ADHOC:-0}" = 1 ]; then
    identity=-
else
    identity=${MUFFLE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1)}
fi
if [ -n "$identity" ] && [ "$identity" != "-" ]; then
    # Hardened runtime and a secure timestamp are what Apple's notary service requires.
    flags="--options runtime --timestamp"
    echo "Signing with $identity"
else
    identity=-
    flags=""
    echo "Signing ad-hoc"
fi
# $flags is intentionally unquoted: it is either empty or two flags.
# Inside-out: Sparkle's helpers, then Sparkle, then the CLI, then the app.
sparkle="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
codesign --force --sign "$identity" $flags "$sparkle/XPCServices/Installer.xpc"
codesign --force --sign "$identity" $flags --preserve-metadata=entitlements "$sparkle/XPCServices/Downloader.xpc"
codesign --force --sign "$identity" $flags "$sparkle/Autoupdate"
codesign --force --sign "$identity" $flags "$sparkle/Updater.app"
codesign --force --sign "$identity" $flags "$app/Contents/Frameworks/Sparkle.framework"
codesign --force --sign "$identity" $flags "$app/Contents/MacOS/muffle"
codesign --force --sign "$identity" $flags "$app"
codesign --verify --strict --deep "$app"

echo "Built $app"
