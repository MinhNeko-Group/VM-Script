#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# Sourcing defines the helper without launching the interactive VM manager.
source "$SCRIPT_DIR/vm-manager-1.sh"

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

assert_converts() {
    local input=$1 max_cpus=$2 expected=$3 actual
    actual=$(cpu_cores_to_percent "$input" "$max_cpus") || fail "expected '$input' (max ${max_cpus} vCPUs) to be accepted"
    [[ "$actual" == "$expected" ]] || fail "'$input' converted to '$actual'; expected '$expected'"
}

assert_rejected() {
    local input=$1 max_cpus=$2
    if cpu_cores_to_percent "$input" "$max_cpus" >/dev/null 2>&1; then
        fail "expected '$input' (max ${max_cpus} vCPUs) to be rejected"
    fi
}

# One decimal place expresses tenths of a core; integer inputs remain supported.
assert_converts '0.1' 1 10
assert_converts '1.0' 1 100
assert_converts '1.4' 2 140
assert_converts '1.6' 2 160
assert_converts '2.5' 3 250
assert_converts '3.0' 3 300
assert_converts '2' 2 200
assert_converts '01.6' 2 160

# Reject zero, values above the vCPU allocation, excess precision and malformed input.
assert_rejected '0' 2
assert_rejected '0.0' 2
assert_rejected '2.1' 2
assert_rejected '256.1' 256
assert_rejected '1.44' 2
assert_rejected '1.' 2
assert_rejected '1,4' 2
assert_rejected ' 1.4' 2
assert_rejected '' 2

printf 'PASS: CPU usage limit decimal parsing and bounds\n'
