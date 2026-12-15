#!/usr/bin/env bash
#
# test-mkv-shrink.sh - integration tests: runs mkv-shrink.sh on synthetic
# videos. Linux with an NVIDIA GPU (NVENC) only; the first run builds the
# fixtures into ${XDG_CACHE_HOME:-~/.cache}/mkv-shrink-tests.
#
# Usage: bash lib/tests/test-mkv-shrink.sh [TEST_NAME...]   (default: all)

set -uo pipefail
export LC_ALL=C

HERE=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")
SHRINK="$HERE/../../mkv-shrink.sh"
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/mkv-shrink-tests"
# No systemd-inhibit re-exec in tests.
export MKV_SHRINK_INHIBITED=1

. "$HERE/assert.sh"
. "$HERE/fixtures.sh"

# The CQ list the current code chooses for sdr.mkv with --block-seconds 5.
SDR_BASELINE_QS="26 25 27"

# fixture NAME...: copies the cached fixtures into the work folder W.
fixture() {
    local f
    for f in "$@"; do
        case $f in
            sdr) fx_sdr "$CACHE" >/dev/null ;;
            hdr10) fx_hdr10 "$CACHE" >/dev/null ;;
            hdr10-nomaster) fx_hdr10 "$CACHE" nomaster >/dev/null ;;
            hdr-ffv1) fx_hdr_ffv1 "$CACHE" >/dev/null ;;
        esac || { echo "cannot build fixture $f" >&2; exit 2; }
        cp -- "$CACHE/$f.mkv" "$W/"
    done
}

# shrink ARGS...: runs mkv-shrink.sh; its log goes to $W/log, its status to RC.
shrink() { bash "$SHRINK" "$@" >"$W/log" 2>&1; RC=$?; LOG=$(cat "$W/log"); }

tag_of() { ffprobe -v error -show_entries format_tags -of json -- "$1" | jq -r '.format.tags | to_entries[] | select(.key | ascii_upcase == "MKV_SHRINK") | .value'; }
qs_of() { tag_of "$1" | sed -n 's/.*CQ per block: \([^;]*\);.*/\1/p'; }

t_sdr_baseline() {
    fixture sdr
    shrink --block-seconds 5 "$W/sdr.mkv"
    assert_eq 0 "$RC" "sdr: exit 0"
    local qs
    qs=$(qs_of "$W/sdr.mkv")
    echo "    CQ per block: $qs"
    assert_eq "$SDR_BASELINE_QS" "$qs" "SDR CQs unchanged"
}

t_default_blocks() {
    fixture sdr
    shrink -n "$W/sdr.mkv"
    assert_eq 0 "$RC" "dry run: exit 0"
    assert_contains "$LOG" "blocks of ~60 s" "default blocks are 1 minute"
}

t_no_space() {
    fixture sdr
    cp -- "$W/sdr.mkv" "$W/sdr2.mkv"
    local before
    before=$(md5sum <"$W/sdr.mkv")
    MKV_SHRINK_SPACE_MARGIN=$((1 << 60)) shrink --block-seconds 5 "$W/sdr.mkv" "$W/sdr2.mkv"
    assert_eq 1 "$RC" "no space: exit 1"
    assert_eq "$before" "$(md5sum <"$W/sdr.mkv")" "no space: original untouched"
    assert_contains "$LOG" "not enough free space" "no space: said why"
    assert_fail "no space: no chunk folder" test -e "$W/.sdr.chunks"
    assert_eq 2 "$(grep -c 'FAILED: not enough free space' "$W/log")" "no space: both files reported FAILED"
    assert_contains "$LOG" "failed 2" "no space: the run went on to the second file"
}

TESTS=("$@")
[ ${#TESTS[@]} -gt 0 ] || mapfile -t TESTS < <(declare -F | awk '$3 ~ /^t_/ && $3 != "t_done" { print $3 }')
for t in "${TESTS[@]}"; do
    echo "$t"
    W=$(mktemp -d -t mkv-shrink-test.XXXXXX)
    "$t"
    [ "$T_FAIL" -gt 0 ] && [ -n "${KEEP:-}" ] && echo "    work kept in $W" || rm -rf -- "$W"
done
t_done
