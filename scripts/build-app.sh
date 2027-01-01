#!/bin/sh
# Builds Muffle.app (menu bar app + muffle CLI) into ./build and signs it.
# Usage: scripts/build-app.sh [--debug] [--variant swiftui|bloodui]
set -eu

cd "$(dirname "$0")/.."
root="$PWD"
config=release
variant=bloodui

while [ "$#" -gt 0 ]; do
    case "$1" in
        --debug) config=debug ;;
        --variant)
            shift
            [ "$#" -gt 0 ] || { echo "missing value for --variant" >&2; exit 2; }
            variant="$1"
            ;;
        --variant=*) variant="${1#--variant=}" ;;
        --universal)
            echo "error: Muffle 0.4.0 targets Apple Silicon (arm64) macOS 15+ only; --universal is no longer supported." >&2
            exit 2
            ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

case "$variant" in
    swiftui|bloodui) ;;
    *) echo "unknown variant: $variant (expected swiftui or bloodui)" >&2; exit 2 ;;
esac

# Bootstrap BloodMuffle.xcframework before SwiftPM resolves Package.swift.
if [ "${MUFFLE_SKIP_BLOOD_BUILD:-0}" != 1 ]; then
    "$root/scripts/build-blood.sh"
fi

# Locate pinned Blood license files to bundle under Contents/Resources/BloodLicenses/.
blood_license_dir="${BLOOD_LICENSES_DIR:-}"
if [ -z "$blood_license_dir" ]; then
    if [ -n "${BLOOD:-}" ] && [ -x "${BLOOD}" ]; then
        blood_license_dir=$(cd "$(dirname "$BLOOD")" && pwd -P)
    elif [ -d "$HOME/.blood/toolchains/v0.0.28" ]; then
        blood_license_dir="$HOME/.blood/toolchains/v0.0.28"
    else
        blood_bin=$(command -v blood || true)
        if [ -n "$blood_bin" ]; then
            blood_license_dir=$(cd "$(dirname "$blood_bin")" && pwd -P)
        fi
    fi
fi
for lic in LICENSE THIRD-PARTY-NOTICES.md UNICODE-LICENSE.txt; do
    if [ -z "$blood_license_dir" ] || [ ! -f "$blood_license_dir/$lic" ]; then
        echo "error: missing Blood license file $lic in ${blood_license_dir:-<unset>}" >&2
        exit 1
    fi
done

# Build exact single-slice arm64 Swift binaries (and Variant B Blood Metal executable if requested).
# Remap build-machine source/debug prefixes on release builds so no local paths ship inside binaries (A-S5-12).
run_swift_build() {
    product="$1"
    if [ "$config" = "release" ]; then
        home_dir="${HOME:-/nonexistent}"
        swift build -c "$config" --arch arm64 --product "$product" \
            -Xswiftc -file-prefix-map -Xswiftc "$root=/muffle" \
            -Xswiftc -debug-prefix-map -Xswiftc "$root=/muffle" \
            -Xswiftc -file-prefix-map -Xswiftc "$home_dir=/home" \
            -Xswiftc -debug-prefix-map -Xswiftc "$home_dir=/home" \
            -Xcc "-ffile-prefix-map=$root=/muffle" \
            -Xcc "-ffile-prefix-map=$home_dir=/home"
    else
        swift build -c "$config" --arch arm64 --product "$product"
    fi
}

if [ "$variant" = "swiftui" ]; then
    run_swift_build MuffleApp
    run_swift_build muffle
    bin=$(swift build -c "$config" --arch arm64 --show-bin-path)
else
    run_swift_build muffle
    bin=$(swift build -c "$config" --arch arm64 --show-bin-path)
    if [ "${MUFFLE_SKIP_BLOOD_UI_BUILD:-0}" != 1 ]; then
        "$root/scripts/build-blood-ui.sh" "--$config"
    fi
fi

app=build/Muffle.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/BloodLicenses" "$app/Contents/Frameworks"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp LICENSE "$app/Contents/Resources/LICENSE"
cp Resources/ThirdPartyNotices.txt "$app/Contents/Resources/ThirdPartyNotices.txt"
for lic in LICENSE THIRD-PARTY-NOTICES.md UNICODE-LICENSE.txt; do
    cp "$blood_license_dir/$lic" "$app/Contents/Resources/BloodLicenses/$lic"
done

# The CLI lives inside the bundle; symlink it onto your PATH if you want it.
cp "$bin/muffle" "$app/Contents/MacOS/muffle"

if [ "$variant" = "swiftui" ]; then
    cp "$bin/MuffleApp" "$app/Contents/MacOS/MuffleApp"
    main_bin="$app/Contents/MacOS/MuffleApp"
else
    cp "build/blood-ui/MuffleBloodUI" "$app/Contents/MacOS/MuffleBloodUI"
    cp "build/blood-ui/lib/libMuffleHost.dylib" "$app/Contents/Frameworks/libMuffleHost.dylib"
    /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable MuffleBloodUI" "$app/Contents/Info.plist"
    main_bin="$app/Contents/MacOS/MuffleBloodUI"
fi

# Sparkle (automatic updates) loads from Contents/Frameworks. Drop build-machine absolute rpaths.
sparkle_src="$bin/Sparkle.framework"
if [ ! -d "$sparkle_src" ] && [ -d ".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" ]; then
    sparkle_src=".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
fi
ditto "$sparkle_src" "$app/Contents/Frameworks/Sparkle.framework"

clean_rpaths() {
    binary="$1"
    load_commands=$(otool -l "$binary")
    printf '%s\n' "$load_commands" | awk '/cmd LC_RPATH$/{getline; getline; print}' \
        | sed -e 's/^ *path //' -e 's/ (offset [0-9]*)$//' | sort -u | while IFS= read -r path; do
        case "$path" in
            @executable_path/../Frameworks|@loader_path/../Frameworks|@loader_path|/usr/lib/swift) ;;
            *) install_name_tool -delete_rpath "$path" "$binary" ;;
        esac
    done
}

clean_rpaths "$main_bin"
clean_rpaths "$app/Contents/MacOS/muffle"
if [ "$variant" = "bloodui" ]; then
    if ! otool -l "$main_bin" | awk '/cmd LC_RPATH$/{getline; getline; print}' \
        | sed -e 's/^ *path //' -e 's/ (offset [0-9]*)$//' | grep -qx '@executable_path/../Frameworks'; then
        install_name_tool -add_rpath "@executable_path/../Frameworks" "$main_bin"
    fi
    clean_rpaths "$app/Contents/Frameworks/libMuffleHost.dylib"
    if ! otool -l "$app/Contents/Frameworks/libMuffleHost.dylib" | awk '/cmd LC_RPATH$/{getline; getline; print}' \
        | sed -e 's/^ *path //' -e 's/ (offset [0-9]*)$//' | grep -qx '@loader_path'; then
        install_name_tool -add_rpath "@loader_path" "$app/Contents/Frameworks/libMuffleHost.dylib"
    fi
fi

# Verify exact single-slice arm64 and anchored platform MACOS / minos 15.0 on every Mach-O binary.
verify_macho() {
    binary="$1"
    archs=$(lipo -archs "$binary")
    if [ "$archs" != "arm64" ]; then
        echo "error: $binary must be single-slice arm64, got: $archs" >&2
        exit 1
    fi
    info=$(vtool -show-build "$binary")
    if ! printf '%s\n' "$info" | grep -Eq '^[[:space:]]*platform MACOS$' \
        || ! printf '%s\n' "$info" | grep -Eq '^[[:space:]]*minos 15\.0(\.0)?[[:space:]]*$'; then
        echo "error: $binary missing exact platform MACOS / minos 15.0" >&2
        exit 1
    fi
}

# Strip debug map / local symbols on release builds and reject any leaked local machine paths (A-S5-12).
# Debug builds preserve source/debug records for local debugging without failing packaging.
strip_and_verify_clean_paths() {
    binary="$1"
    if [ "$config" = "release" ]; then
        strip -S -x "$binary"
        if strings -a "$binary" | grep -Eq '(/Users/|/Volumes/)'; then
            echo "error: $binary contains leaked local machine paths" >&2
            exit 1
        fi
        if nm -pa "$binary" 2>/dev/null | grep -Eq '(/Users/|/Volumes/)'; then
            echo "error: $binary symbol table contains leaked local machine paths" >&2
            exit 1
        fi
    fi
}

verify_macho "$main_bin"
verify_macho "$app/Contents/MacOS/muffle"
strip_and_verify_clean_paths "$main_bin"
strip_and_verify_clean_paths "$app/Contents/MacOS/muffle"
if [ "$variant" = "bloodui" ]; then
    verify_macho "$app/Contents/Frameworks/libMuffleHost.dylib"
    strip_and_verify_clean_paths "$app/Contents/Frameworks/libMuffleHost.dylib"
fi

# Other accounts on a shared Mac also need read and executable access (preserves owner bits).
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

# Inside-out: Sparkle helpers, Sparkle, optional libMuffleHost.dylib, CLI, then app bundle.
sparkle="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
codesign --force --sign "$identity" $flags "$sparkle/XPCServices/Installer.xpc"
codesign --force --sign "$identity" $flags --preserve-metadata=entitlements "$sparkle/XPCServices/Downloader.xpc"
codesign --force --sign "$identity" $flags "$sparkle/Autoupdate"
codesign --force --sign "$identity" $flags "$sparkle/Updater.app"
codesign --force --sign "$identity" $flags "$app/Contents/Frameworks/Sparkle.framework"
if [ "$variant" = "bloodui" ]; then
    codesign --force --sign "$identity" $flags "$app/Contents/Frameworks/libMuffleHost.dylib"
fi
codesign --force --sign "$identity" $flags "$app/Contents/MacOS/muffle"
codesign --force --sign "$identity" $flags "$app"
codesign --verify --strict --deep "$app"

echo "Built $app (variant=$variant, arm64, macOS 15+)"
