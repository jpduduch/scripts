#!/usr/bin/env bash
#
# test-bd-encode.sh - bd-encode.sh on a synthetic video: the encoder question,
# --night, and blocks on an MP4. Linux with an NVIDIA GPU (NVENC) and a power
# profile service only.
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
ask() { HOME=$W XDG_CONFIG_HOME=$W bash "$ENCODE" --disc 25 --discs 1 "$@" "$W/film.mp4"; }
run() { ask --preset ultrafast "$@"; }

printf 'x\n9\n1\n' | ask --choose >"$W/out" 2>"$W/log"
assert_eq 0 "$?" "choose: exit 0"
assert_eq slow "$(cat "$W/out")" "choose: only the encoder's name on stdout"
assert_contains "$(cat "$W/log")" "1) x265 slow: ~0h" "choose: each encoder with its time"
assert_eq 2 "$(grep -c 'Please type a number' "$W/log")" "choose: asks again after a wrong answer"
ask >"$W/out" 2>"$W/log" </dev/null
assert_eq 1 "$?" "no answer: stops"
assert_contains "$(cat "$W/log")" "--preset picks one" "no answer: says how to skip the question"
ask --estimate >"$W/out" 2>"$W/log" </dev/null
assert_eq 0 "$?" "estimate: shows the times without asking"
assert_fail "estimate: no samples of so short a film" grep -q "VMAF points" "$W/log"
# The samples, at a size this film could have (1 Mb/s, then a tenth): a disc
# filled with 20 seconds is more than NVENC takes. The timing is stood in for.
quality_at() {
    ( export CE_SAMPLE_SECONDS=0.5
      . "$ENCODE"; set +e
      VIDEO=$src DURATION=20 FRAMES=480 VHEIGHT=360 VIDEO_BUDGET=$1 WORK=$(mktemp -d -p "$W") BURN_SECONDS=0
      projected_seconds() { echo 60; }
      show_options ) 2>&1
}
quality_at 2500000 >"$W/log" & quality_at 250000 >"$W/log2"; wait
assert_contains "$(cat "$W/log")" "by 4 samples, the worst 2 s of a scene lose ~" "samples: the quality to expect, shown with the times"
lost() { sed -n 's/.*, ~\([0-9.]*\) in the hardest.*/\1/p' "$1"; }
assert_ok "samples: a smaller disc loses more ($(lost "$W/log"), $(lost "$W/log2"))" awk -v a="$(lost "$W/log")" -v b="$(lost "$W/log2")" 'BEGIN { exit !(a != "" && b > a) }'
assert_ok "estimate: nothing encoded" test ! -e "$W/Videos/temp/film.bd.mkv"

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

# An MP4 by blocks: its clock is not the encode's (Matroska), and the frames
# must pair up all the same.
rm -f -- "$W/Videos/temp/film.bd.mkv"
ask --preset blocks >"$W/out" 2>"$W/log"
assert_eq 0 "$?" "blocks, MP4: exit 0"
assert_ok "blocks, MP4: the encode is there" test -s "$W/Videos/temp/film.bd.mkv"
loss=$(sed -n 's/.*CQ 15: loss *\([0-9.-]*\),.*/\1/p' "$W/log")
assert_near 0 "$loss" 2 "blocks, MP4: hardly any loss at CQ 15"
[ "$T_FAIL" -eq 0 ] || tail -n 15 "$W/log"
t_done
