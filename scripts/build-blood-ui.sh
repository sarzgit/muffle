#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"

# Builds Variant B (native Blood pkg/ui Metal Crema executable + libMuffleHost.dylib)
# using the exact pinned Blood 0.0.28 toolchain for macOS 15+ arm64.
expected_version='blood 0.0.28 (#43475fb3,'
expected_bin_sha256='b08e3888f5d24aa9f7974c3585361fc6866b51a3793bbb1fc89dbab342969eef'

raw_compiler="${BLOOD:-}"
if [[ -z "$raw_compiler" ]]; then
    if [[ -x "$HOME/.blood/toolchains/v0.0.28/blood" ]]; then
        raw_compiler="$HOME/.blood/toolchains/v0.0.28/blood"
    else
        raw_compiler=$(command -v blood || true)
    fi
fi
if [[ -z "$raw_compiler" || ! -x "$raw_compiler" ]]; then
    echo "error: Blood 0.0.28 not found" >&2
    exit 1
fi
compiler_dir=$(cd "$(dirname "$raw_compiler")" && pwd -P)
compiler="$compiler_dir/$(basename "$raw_compiler")"
actual_bin_sha=$(shasum -a 256 "$compiler" | awk '{print $1}')
if [[ "$actual_bin_sha" != "$expected_bin_sha256" ]]; then
    echo "error: Blood compiler binary SHA-256 mismatch" >&2
    exit 1
fi
ver=$("$compiler" --version)
if [[ "$ver" != ${expected_version}* ]]; then
    echo "error: Expected Blood 0.0.28 (#43475fb3), got: $ver" >&2
    exit 1
fi

config="release"
for arg in "$@"; do
    case "$arg" in
        --debug) config="debug" ;;
        --release) config="release" ;;
        *) echo "unknown option: $arg" >&2; exit 2 ;;
    esac
done

# 1. Ensure BloodMuffle.xcframework is built first.
if [[ ! -d "$root/build/BloodMuffle.xcframework" ]]; then
    "$root/scripts/build-blood.sh"
fi

# 2. Build libMuffleHost.dylib (exports ONLY _muffle_host_* symbols, zero Blood RT leakage).
if [[ "$config" == "release" ]]; then
    home_dir="${HOME:-/nonexistent}"
    swift build -c "$config" --arch arm64 --product MuffleHost \
        -Xswiftc -file-prefix-map -Xswiftc "$root=/muffle" \
        -Xswiftc -debug-prefix-map -Xswiftc "$root=/muffle" \
        -Xswiftc -file-prefix-map -Xswiftc "$home_dir=/home" \
        -Xswiftc -debug-prefix-map -Xswiftc "$home_dir=/home" \
        -Xcc "-ffile-prefix-map=$root=/muffle" \
        -Xcc "-ffile-prefix-map=$home_dir=/home"
else
    swift build -c "$config" --arch arm64 --product MuffleHost
fi
bin_dir=$(swift build -c "$config" --arch arm64 --show-bin-path)
dylib="$bin_dir/libMuffleHost.dylib"
if [[ ! -f "$dylib" ]]; then
    echo "error: missing $dylib" >&2
    exit 1
fi

# Verify libMuffleHost.dylib exports ONLY _muffle_host_* symbols and is arm64 + minos 15.0.
bad_syms=$(nm -gU "$dylib" | awk '{print $3}' | grep -v '^_muffle_host_' || true)
if [[ -n "$bad_syms" ]]; then
    echo "error: libMuffleHost.dylib leaked non-host symbols: $bad_syms" >&2
    exit 1
fi
if [[ "$(lipo -archs "$dylib")" != "arm64" ]]; then
    echo "error: libMuffleHost.dylib is not single-slice arm64" >&2
    exit 1
fi
vtool_dylib=$(vtool -show-build "$dylib")
if ! grep -Eq '^[[:space:]]*platform MACOS$' <<< "$vtool_dylib" || ! grep -Eq '^[[:space:]]*minos 15\.0$' <<< "$vtool_dylib"; then
    echo "error: libMuffleHost.dylib missing exact platform MACOS / minos 15.0" >&2
    exit 1
fi

mkdir -p "$root/Blood/MuffleUI/lib" "$root/build/blood-ui/lib"
rm -rf "$root/Blood/MuffleUI/Frameworks"
cp -f "$dylib" "$root/Blood/MuffleUI/lib/libMuffleHost.dylib"
cp -f "$dylib" "$root/build/blood-ui/lib/libMuffleHost.dylib"
# Copy Sparkle.framework beside build/blood-ui/lib/ for standalone local testing (never inside Blood/MuffleUI/).
sparkle_src="$bin_dir/Sparkle.framework"
if [[ ! -d "$sparkle_src" && -d "$root/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" ]]; then
    sparkle_src="$root/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
fi
if [[ -d "$sparkle_src" ]]; then
    rm -rf "$root/build/blood-ui/Frameworks"
    mkdir -p "$root/build/blood-ui/Frameworks"
    ditto "$sparkle_src" "$root/build/blood-ui/Frameworks/Sparkle.framework"
fi

# 3. Test MuffleUIKit (pure Blood UI + headless scene tests), check, lint, and build MuffleBloodUI.
(
    cd "$root/Blood"
    "$compiler" test MuffleUIKit
    "$compiler" check MuffleUIKit
    "$compiler" lint MuffleUIKit
    "$compiler" check MuffleUI
    "$compiler" lint MuffleUI
    if [[ "$config" == "release" ]]; then
        "$compiler" build MuffleUI --release --target macos-arm64 -o "$root/build/blood-ui/MuffleBloodUI"
    else
        "$compiler" build MuffleUI --dev --target macos-arm64 -o "$root/build/blood-ui/MuffleBloodUI"
    fi
)

# Verify exact single-slice arm64 and minos 15.0 on MuffleBloodUI executable.
exe="$root/build/blood-ui/MuffleBloodUI"
if [[ "$(lipo -archs "$exe")" != "arm64" ]]; then
    echo "error: MuffleBloodUI is not single-slice arm64" >&2
    exit 1
fi
vtool_exe=$(vtool -show-build "$exe")
if ! grep -Eq '^[[:space:]]*platform MACOS$' <<< "$vtool_exe" || ! grep -Eq '^[[:space:]]*minos 15\.0$' <<< "$vtool_exe"; then
    echo "error: MuffleBloodUI missing exact platform MACOS / minos 15.0" >&2
    exit 1
fi

echo "ok: built Variant B native Blood Metal UI -> $exe (arm64, minos 15.0 verified)"
