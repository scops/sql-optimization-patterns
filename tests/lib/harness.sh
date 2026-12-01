#!/usr/bin/env bash
# =============================================================================
# Shared helpers for the Docker-based validation harnesses (tests/<engine>/).
# Source this file; do not execute it.
# =============================================================================
# Each harness starts a disposable container from an official image, seeds a
# throwaway database, runs the diagnostic scripts and asserts on their output.
# The container is always removed on exit unless --keep is given.

FAILS=0
PASSES=0
INTERRUPTED=0
KEEP=0
CONTAINER=""

pass() { echo "  PASS  $*"; PASSES=$((PASSES + 1)); }
fail() { echo "  FAIL  $*"; FAILS=$((FAILS + 1)); }

# expect <file> <extended regex> <description>
expect()     { if grep -qE -- "$2" "$1"; then pass "$3"; else fail "$3"; fi; }
expect_not() { if grep -qE -- "$2" "$1"; then fail "$3"; else pass "$3"; fi; }

# no_errors <file> <label> <error regex>: the script ran and reported no error
no_errors() {
    local n; n=$(grep -cE -- "$3" "$1")
    grep -qE '^[a-z_0-9]+\|' "$1" || n=$((n + 1))   # no result rows at all = it did not run
    if [ "$n" -eq 0 ]; then pass "$2: no SQL errors"
    else fail "$2: $n SQL error(s)"; grep -E -- "$3" "$1" | head -5 | sed 's/^/        /'; fi
}

require_docker() {
    command -v docker >/dev/null 2>&1 || { echo "docker not found" >&2; exit 2; }
    docker info >/dev/null 2>&1 || { echo "docker daemon not reachable" >&2; exit 2; }
}

# harness_cleanup <output dir label>: EXIT trap body
harness_cleanup() {
    echo "== Cleanup"
    if [ -n "$CONTAINER" ]; then
        if [ "$KEEP" -eq 1 ]; then
            echo "  --keep: container $CONTAINER left running (remove with: docker rm -f $CONTAINER)"
        elif docker rm -f -v "$CONTAINER" >/dev/null 2>&1; then
            echo "  Removed container $CONTAINER"
        else
            echo "  WARNING: could not remove container $CONTAINER"; FAILS=$((FAILS + 1))
        fi
    fi
    echo
    if [ "$INTERRUPTED" -eq 1 ]; then
        echo "== Result: INTERRUPTED after $PASSES passed, $FAILS failed — run incomplete"
        exit 130
    fi
    echo "== Result: $PASSES passed, $FAILS failed (outputs in $1)"
    [ "$FAILS" -eq 0 ] && exit 0 || exit 1
}
