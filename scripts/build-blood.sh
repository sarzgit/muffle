#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"

# Pinned Blood 0.0.28 compiler for macOS 15+ arm64.
expected_version='blood 0.0.28 (#43475fb3,'
expected_bin_sha256='b08e3888f5d24aa9f7974c3585361fc6866b51a3793bbb1fc89dbab342969eef'
expected_archive_sha256='67037f4b13d6e8eacfd9f320dac2a02f9f6fe393263bed06d02ba281db2d9ee1'

raw_compiler="${BLOOD:-}"
if [[ -z "$raw_compiler" ]]; then
    if [[ -x "$HOME/.blood/toolchains/v0.0.28/blood" ]]; then
        raw_compiler="$HOME/.blood/toolchains/v0.0.28/blood"
    else
        raw_compiler=$(command -v blood || true)
    fi
fi
if [[ -z "$raw_compiler" || ! -x "$raw_compiler" ]]; then
    echo "error: Blood 0.0.28 not found. Install with 'blood toolchain install 0.0.28' or set BLOOD=/path/to/blood" >&2
    exit 1
fi

# Resolve compiler to an absolute canonical path BEFORE hashing so `cd` never changes resolution (A2-S2-12).
compiler_dir=$(cd "$(dirname "$raw_compiler")" && pwd -P)
compiler="$compiler_dir/$(basename "$raw_compiler")"
if [[ ! -f "$compiler" || ! -x "$compiler" ]]; then
    echo "error: Resolved Blood compiler path is not an executable file: $compiler" >&2
    exit 1
fi

# Verify binary provenance unconditionally BEFORE executing the compiler.
actual_bin_sha=$(shasum -a 256 "$compiler" | awk '{print $1}')
if [[ "$actual_bin_sha" != "$expected_bin_sha256" ]]; then
    echo "error: Blood compiler binary SHA-256 mismatch: expected $expected_bin_sha256, got $actual_bin_sha" >&2
    exit 1
fi

if [[ -f "$compiler_dir/.archive-sha256" ]]; then
    actual_archive_sha=$(tr -d '[:space:]' < "$compiler_dir/.archive-sha256")
    if [[ "$actual_archive_sha" != "$expected_archive_sha256" ]]; then
        echo "error: Blood toolchain archive SHA-256 mismatch: expected $expected_archive_sha256, got $actual_archive_sha" >&2
        exit 1
    fi
fi

ver=$("$compiler" --version)
if [[ "$ver" != ${expected_version}* ]]; then
    echo "error: Expected Blood 0.0.28 (#43475fb3), got: $ver" >&2
    exit 1
fi

mkdir -p "$root/build"
work=$(mktemp -d "$root/build/blood.XXXXXXXX")
trap 'rm -rf "$work"' EXIT

(
    cd "$root/Blood/MuffleCore"
    "$compiler" test
    "$compiler" check
    "$compiler" lint
    mkdir -p "$work/macos-arm64/include"
    "$compiler" build --release --emit staticlib --target macos-arm64 \
        --emit-header "$work/macos-arm64/include/BloodMuffle.h" \
        -o "$work/macos-arm64/libBloodMuffle.a"
)

cat > "$work/macos-arm64/include/module.modulemap" <<'EOF'
module BloodMuffle {
    header "BloodMuffle.h"
    export *
}
EOF

# Verify exact single-slice arm64 and anchored platform MACOS / minos 15.0 on EVERY archive member.
archs=$(lipo -archs "$work/macos-arm64/libBloodMuffle.a")
if [[ "$archs" != "arm64" ]]; then
    echo "error: expected arm64 staticlib, got: $archs" >&2
    exit 1
fi
mkdir -p "$work/vtool-check"
(
    cd "$work/vtool-check"
    ar -x "$work/macos-arm64/libBloodMuffle.a"
    obj_count=0
    for obj in *.o; do
        [[ -f "$obj" ]] || continue
        obj_count=$((obj_count + 1))
        info=$(vtool -show-build "$obj")
        if ! grep -Eq '^[[:space:]]*platform MACOS$' <<< "$info" || ! grep -Eq '^[[:space:]]*minos 15\.0$' <<< "$info"; then
            echo "error: BloodMuffle object $obj missing exact platform MACOS / minos 15.0" >&2
            exit 1
        fi
    done
    if [[ "$obj_count" -eq 0 ]]; then
        echo "error: BloodMuffle static archive contained zero .o members" >&2
        exit 1
    fi
)

xcodebuild -create-xcframework \
    -library "$work/macos-arm64/libBloodMuffle.a" \
    -headers "$work/macos-arm64/include" \
    -output "$work/BloodMuffle.xcframework" >/dev/null

rm -rf "$root/build/BloodMuffle.xcframework"
mv "$work/BloodMuffle.xcframework" "$root/build/BloodMuffle.xcframework"
echo "ok: built $root/build/BloodMuffle.xcframework (arm64, minos 15.0 verified on all archive members)"
