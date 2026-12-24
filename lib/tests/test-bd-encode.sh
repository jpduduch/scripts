#!/usr/bin/env bash
#
# test-bd-encode.sh - bd-encode.sh --night on a synthetic video. Linux with a
# power profile service only.
#
# Usage: bash lib/tests/test-bd-encode.sh

set -uo pipefail
export LC_ALL=C BD_INHIBITED=1

HERE=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")
ENCODE="$HERE/../../bd-encode.sh"
. "$HERE/assert.sh"
. "$HERE/fixtures.sh"

W=$(mktemp -d -t bd-encode-test.XXXXXX)
trap 'rm -rf -- "$W"' EXIT
src=$(fx_sdr "${XDG_CACHE_HOME:-$HOME/.cache}/mkv-shrink-tests") || exit 2
# Too big for one 25 GB disc: a short MP4 with a (sparse) tail of zeros, which
# readers of MP4 ignore (those of Matroska read through it).
ffmpeg -nostdin -v error -i "$src" -c copy -movflags +faststart "$W/film.mp4" || exit 2
truncate -s 30G "$W/film.mp4"
# ~/Videos/temp goes in the test's folder.
run() { HOME=$W XDG_CONFIG_HOME=$W bash "$ENCODE" --disc 25 --discs 1 --preset ultrafast "$@" "$W/film.mp4"; }

before=$(holds)
DBUS_SYSTEM_BUS_ADDRESS=unix:path=/nonexistent run --night >"$W/out" 2>"$W/log"
assert_eq 1 "$?" "night: stops when the profile cannot be held"
assert_contains "$(cat "$W/log")" "cannot hold the power-saver profile: error:" "night: says why"
assert_eq "" "$(cat "$W/out")" "night: nothing encoded then"

run --night >"$W/out" 2>"$W/log" &
pid=$!
assert_eq "$((before + 1))" "$(wait_holds "$((before + 1))")" "night: profile held while running"
wait "$pid"
assert_eq 0 "$?" "night: exit 0"
assert_eq "$W/Videos/temp/film.bd.mkv" "$(cat "$W/out")" "night: only the encode's path on stdout"
assert_ok "night: the encode is there" test -s "$W/Videos/temp/film.bd.mkv"
assert_eq "$before" "$(wait_holds "$before")" "night: profile given back at the end"
[ "$T_FAIL" -eq 0 ] || tail -n 15 "$W/log"
t_done
