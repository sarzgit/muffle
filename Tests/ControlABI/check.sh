#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
root="$PWD"
hdr="$root/build/BloodMuffle.xcframework/macos-arm64/Headers"
lib="$root/build/BloodMuffle.xcframework/macos-arm64/libBloodMuffle.a"

if [[ ! -f "$lib" ]]; then
    echo "error: missing $lib - run scripts/build-blood.sh first" >&2
    exit 1
fi

# Unique per-invocation owned temporary directories so concurrent runs never collide (A3-S2-12).
probe_dir=$(mktemp -d "${TMPDIR:-/tmp}/muffle-abi-probe.XXXXXX")
rel_dir=$(mktemp -d "$root/build/rel-blood.XXXXXX")
trap 'rm -rf "$probe_dir" "$rel_dir"' EXIT

fake_bin="$probe_dir/fake-blood"
probe_bin="$probe_dir/abi-probe"

# 1. Verify build-blood.sh rejects tampered compiler (absolute AND relative path) BEFORE executing it.
cat > "$fake_bin" <<'EOF'
#!/bin/sh
echo "EXECUTED_UNVERIFIED_BINARY" >&2
exit 0
EOF
chmod +x "$fake_bin"
cp "$fake_bin" "$rel_dir/blood"
chmod +x "$rel_dir/blood"

set +e
err_out=$(BLOOD="$fake_bin" "$root/scripts/build-blood.sh" 2>&1)
err_rc=$?
rel_out=$(BLOOD="build/$(basename "$rel_dir")/blood" "$root/scripts/build-blood.sh" 2>&1)
rel_rc=$?
set -e
if [[ $err_rc -eq 0 ]] || ! grep -q "SHA-256 mismatch" <<< "$err_out" || grep -q "EXECUTED_UNVERIFIED_BINARY" <<< "$err_out"; then
    echo "error: build-blood.sh failed provenance rejection check: rc=$err_rc out=$err_out" >&2
    exit 1
fi
if [[ $rel_rc -eq 0 ]] || ! grep -q "SHA-256 mismatch" <<< "$rel_out" || grep -q "EXECUTED_UNVERIFIED_BINARY" <<< "$rel_out"; then
    echo "error: build-blood.sh failed relative-path provenance rejection check: rc=$rel_rc out=$rel_out" >&2
    exit 1
fi

# 2. Verify anchored minos 15.0 regex rejects 15.0.1 and accepts 15.0 (A2-S2-12).
if grep -Eq '^[[:space:]]*minos 15\.0$' <<< "      minos 15.0.1"; then
    echo "error: minos regex erroneously accepted 15.0.1" >&2
    exit 1
fi
if ! grep -Eq '^[[:space:]]*minos 15\.0$' <<< "      minos 15.0"; then
    echo "error: minos regex rejected valid 15.0" >&2
    exit 1
fi

# 3. Verify build-blood.sh rejects missing compiler path cleanly.
set +e
miss_out=$(BLOOD="/nonexistent/blood-missing" "$root/scripts/build-blood.sh" 2>&1)
miss_rc=$?
set -e
if [[ $miss_rc -eq 0 ]]; then
    echo "error: build-blood.sh accepted missing compiler path" >&2
    exit 1
fi

# 4. Compile and run strict C11 ABI, guard-byte, zero-alloc, trap, and OOM probe inside unique temp dir.
clang -std=c11 -Wall -Wextra -Werror \
    -I"$hdr" \
    "$root/Tests/ControlABI/abi_probe.c" \
    "$lib" \
    -o "$probe_bin"
"$probe_bin"

# 5. Negative check: a zero-returning trapped invocation fails ASSERT_NO_TRAP() immediately (rc=42)
#    before any subsequent export can run and mask blood_last_trap_code() (A9-S2-06).
set +e
neg_out=$("$probe_bin" --negative-zero-trap 2>&1)
neg_rc=$?
set -e
if [[ $neg_rc -ne 42 ]] || ! grep -q "TRAP_DETECTED" <<< "$neg_out" || grep -q "UNEXPECTED_NEXT_EXPORT_REACHED" <<< "$neg_out"; then
    echo "error: abi_probe negative zero-trap check failed: rc=$neg_rc out=$neg_out" >&2
    exit 1
fi
