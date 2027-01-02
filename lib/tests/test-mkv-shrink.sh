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
. "$HERE/../hdr.sh"

# The CQ list the current code chooses for sdr.mkv with --block-seconds 5.
# It depends on the GPU: recorded on an RTX 5070 Ti (a GTX 1650 Ti: 26 25 27).
SDR_BASELINE_QS="27 26 29"

# fixture NAME...: copies the cached fixtures into the work folder W.
fixture() {
    local f
    for f in "$@"; do
        case $f in
            sdr) fx_sdr "$CACHE" >/dev/null ;;
            hdr10) fx_hdr10 "$CACHE" >/dev/null ;;
            hdr10-nomaster) fx_hdr10 "$CACHE" nomaster >/dev/null ;;
            hdr-ffv1) fx_hdr_ffv1 "$CACHE" >/dev/null ;;
            cover) fx_cover "$CACHE" >/dev/null ;;
            dv81) fx_dv81 "$CACHE" >/dev/null ;;
            hdr10plus) fx_hdr10plus "$CACHE" >/dev/null ;;
            dv-hdr10plus) fx_dv_hdr10plus "$CACHE" >/dev/null ;;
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
    assert_contains "$LOG" "        next CQ " "sdr: the search logs where it aims"
    assert_contains "$LOG" "block 1/3 -> CQ 27," "sdr: block 1 logged"
    assert_contains "$(grep 'block 1/3 ->' "$W/log")" "left for this file's blocks" "sdr: time left after block 1"
    assert_fail "sdr: no time left after the last block" grep -q "block 3/3 ->.*left for" "$W/log"
}

# The secant search's decisions, on made-up tries ("Q ratio verdict"): no
# encoding. sn MIN MAX SLOPE LAST TRIES...
t_night() {
    fixture sdr
    local before pid
    before=$(holds)
    # Killed outright: the profile is still given back.
    # (On its own copy: an orphaned ffmpeg may still be writing there.)
    mkdir "$W/killed" && cp -- "$W/sdr.mkv" "$W/killed/"
    bash "$SHRINK" --night --block-seconds 5 "$W/killed/sdr.mkv" >"$W/killed/log" 2>&1 &
    pid=$!
    assert_eq "$((before + 1))" "$(wait_holds "$((before + 1))")" "night: profile held while running"
    kill -9 "$pid"; wait "$pid" 2>/dev/null
    assert_eq "$before" "$(wait_holds "$before")" "night: profile given back after kill -9"
    shrink --night --block-seconds 5 "$W/sdr.mkv"
    assert_eq 0 "$RC" "night: exit 0"
    assert_eq "$SDR_BASELINE_QS" "$(qs_of "$W/sdr.mkv")" "night: same CQs as without it"
    assert_eq "$before" "$(wait_holds "$before")" "night: profile given back at the end"
}

t_secant_next() {
    sn() { local a=$1 b=$2 c=$3 d=$4; shift 4; echo $(printf '%s\n' "$@" | (. "$HERE/../chunk-encode.sh"; ce_secant_next "$a" "$b" "$c" "$d")); }
    assert_eq "try 23 20" "$(sn 4 32 0.2 20 '20 0.5 pass')" "secant: first step up, from the slope"
    assert_eq "try 16 20" "$(sn 4 32 0.2 20 '20 2 fail')" "secant: first step down, from the slope"
    assert_eq "try 28 20" "$(sn 4 32 0.2 20 '20 0.005 pass')" "secant: at most 8 steps at once"
    assert_eq "try 23 20 26" "$(sn 4 32 0.2 26 '20 0.5 pass' '26 1.5 fail')" "secant: the line through the bracket"
    assert_eq "try 14 18 20" "$(sn 4 32 0.2 18 '20 3 fail' '18 2 fail')" "secant: the line through two fails"
    assert_eq "try 21 20 23" "$(sn 4 32 0.2 23 '20 0.99 pass' '23 1.01 fail')" "secant: inside the bracket"
    assert_eq "stop 22" "$(sn 4 32 0.2 23 '22 0.9 pass' '23 1.1 fail')" "secant: a pass next to a fail"
    assert_eq "stop 32" "$(sn 4 32 0.2 32 '32 0.5 pass')" "secant: a pass at the top"
    assert_eq "stop none" "$(sn 4 32 0.2 4 '6 1.2 fail' '4 1.5 fail')" "secant: a fail at the bottom"
    assert_eq "stop 11" "$(sn 4 32 0.2 9 '10 1.1 fail' '11 0.9 pass' '12 1.2 fail' '9 0.95 pass')" "secant: scores out of order"
    local sl
    sl=$(printf '24 1.2\n20 0.5\n' | (. "$HERE/../chunk-encode.sh"; ce_secant_slope 0.2))
    assert_near 0.2189 "$sl" 0.0001 "secant: a block's slope, lowest to highest Q"
    assert_eq 0.200000 "$(echo '20 0.5' | (. "$HERE/../chunk-encode.sh"; ce_secant_slope 0.2))" "secant: one try keeps the slope"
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

vstream() { ffprobe -v error -select_streams v:0 -show_streams -of json -- "$1" | jq -c '.streams[0]'; }

t_hdr10() {
    fixture hdr10
    shrink --hdr --block-seconds 5 "$W/hdr10.mkv"
    assert_eq 0 "$RC" "hdr10: exit 0"
    local v
    v=$(vstream "$W/hdr10.mkv")
    assert_eq hevc "$(jq -r .codec_name <<<"$v")" "hdr10: HEVC"
    assert_eq smpte2084 "$(jq -r .color_transfer <<<"$v")" "hdr10: PQ transfer"
    assert_eq bt2020 "$(jq -r .color_primaries <<<"$v")" "hdr10: BT.2020 primaries"
    assert_near 1000 "$(jq -r '.side_data_list[]? | select(.side_data_type == "Mastering display metadata") | .max_luminance | split("/") | map(tonumber) | .[0] / .[1]' <<<"$v")" 0.001 "hdr10: mastering max luminance 1000"
    assert_eq 1000 "$(jq -r '.side_data_list[]? | select(.side_data_type == "Content light level metadata") | .max_content' <<<"$v")" "hdr10: MaxCLL 1000"
    assert_contains "$(tag_of "$W/hdr10.mkv")" "HDR10" "hdr10: tag says HDR10"
    assert_eq 1 "$(ffprobe -v error -select_streams a -show_entries stream=index -of csv=p=0 "$W/hdr10.mkv" | wc -l)" "hdr10: audio kept"
}

vmd5() { ffmpeg -nostdin -v error -i "$1" -map 0:v:0 -c copy -f md5 -; }

t_hdr_deterministic() {
    # The same HDR file encoded twice, apart: the same CQs and video bytes.
    local run qs=() md5=()
    for run in 1 2; do
        mkdir "$W/$run"
        fx_hdr10 "$CACHE" >/dev/null && cp -- "$CACHE/hdr10.mkv" "$W/$run/"
        shrink --hdr --block-seconds 5 "$W/$run/hdr10.mkv"
        assert_eq 0 "$RC" "deterministic: run $run exit 0"
        qs+=("$(qs_of "$W/$run/hdr10.mkv")")
        md5+=("$(vmd5 "$W/$run/hdr10.mkv")")
    done
    echo "    CQ per block: ${qs[0]} / ${qs[1]}"
    assert_eq "${qs[0]}" "${qs[1]}" "deterministic: same CQs"
    assert_eq "${md5[0]}" "${md5[1]}" "deterministic: same video bytes"
}

t_hdr10_nomaster() {
    fixture hdr10-nomaster
    shrink --hdr --block-seconds 5 "$W/hdr10-nomaster.mkv"
    assert_eq 0 "$RC" "nomaster: exit 0"
    local v
    v=$(vstream "$W/hdr10-nomaster.mkv")
    assert_eq smpte2084 "$(jq -r .color_transfer <<<"$v")" "nomaster: PQ transfer"
    assert_eq "" "$(jq -r '.side_data_list[]? | select(.side_data_type == "Mastering display metadata") | .side_data_type' <<<"$v")" "nomaster: no mastering data made up"
}

t_hdr_without_flag() {
    fixture hdr10 hdr-ffv1
    local a b
    a=$(md5sum <"$W/hdr10.mkv") b=$(md5sum <"$W/hdr-ffv1.mkv")
    shrink --block-seconds 5 "$W/hdr10.mkv" "$W/hdr-ffv1.mkv"
    assert_eq 0 "$RC" "no --hdr: exit 0"
    assert_eq 2 "$(grep -c 'skip: HDR video' "$W/log")" "no --hdr: both skipped as HDR"
    assert_eq "$a" "$(md5sum <"$W/hdr10.mkv")" "no --hdr: hevc untouched"
    assert_eq "$b" "$(md5sum <"$W/hdr-ffv1.mkv")" "no --hdr: ffv1 untouched"
}

t_hdr_ffv1() {
    fixture hdr-ffv1
    shrink --hdr --block-seconds 5 --min-saving 0 "$W/hdr-ffv1.mkv"
    assert_eq 0 "$RC" "ffv1 --hdr: exit 0"
    assert_eq hevc "$(jq -r .codec_name <<<"$(vstream "$W/hdr-ffv1.mkv")")" "ffv1 --hdr: encoded"
}

t_drop_dynamic_needs_hdr() {
    fixture sdr
    shrink --drop-dynamic -n "$W/sdr.mkv"
    assert_fail "--drop-dynamic alone: fails" test "$RC" -eq 0
    assert_contains "$LOG" "--drop-dynamic needs --hdr" "--drop-dynamic alone: said why"
}

# covers FILE: "filename mimetype" of each cover picture, and the number of
# real video tracks, as mkvmerge sees them.
covers() {
    ffprobe -v error -show_streams -of json -- "$1" |
        jq -r '.streams[] | select(.disposition.attached_pic == 1) | "\(.tags.filename) \(.tags.mimetype)"'
    mkvmerge -J "$1" | jq -r '"video tracks: \([.tracks[] | select(.type == "video")] | length)"'
}

t_cover() {
    fixture cover
    local want
    want=$(covers "$W/cover.mkv")
    shrink --block-seconds 5 "$W/cover.mkv"
    assert_eq 0 "$RC" "cover: exit 0"
    assert_eq "$want" "$(covers "$W/cover.mkv")" "cover: poster still an attachment, one video track"
    cp -- "$CACHE/cover.mkv" "$W/fixed.mkv"
    shrink --crf 30 "$W/fixed.mkv"
    assert_eq 0 "$RC" "cover --crf: exit 0"
    assert_eq "$want" "$(covers "$W/fixed.mkv")" "cover --crf: poster still an attachment, one video track"
}

t_orphan_chunks() {
    fixture sdr
    shrink --block-seconds 5 "$W/sdr.mkv"
    assert_eq 0 "$RC" "orphan: first run exit 0"
    mkdir "$W/.sdr.chunks" && touch "$W/.sdr.chunks/b0.q20.mkc"
    shrink -n "$W/sdr.mkv"
    assert_contains "$LOG" "would remove leftover block work" "orphan -n: says it would remove"
    assert_ok "orphan -n: folder kept" test -d "$W/.sdr.chunks"
    shrink "$W/sdr.mkv"
    assert_eq 0 "$RC" "orphan: exit 0"
    assert_contains "$LOG" "skip: done already" "orphan: skipped as done"
    assert_contains "$LOG" "removing leftover block work" "orphan: says it removes"
    assert_fail "orphan: folder gone" test -e "$W/.sdr.chunks"
}

t_resume() {
    fixture sdr
    local before pid i
    before=$(md5sum <"$W/sdr.mkv")
    # Job control: the run gets its own process group and takes SIGINT the
    # way Ctrl-C would deliver it (a plain background job ignores SIGINT).
    set -m
    bash "$SHRINK" --block-seconds 5 "$W/sdr.mkv" >"$W/log1" 2>&1 &
    pid=$!
    set +m
    for ((i = 0; i < 600; i++)); do [ -e "$W/.sdr.chunks/b0.done" ] && break; sleep 0.1; done
    kill -INT -- "-$pid"
    wait "$pid"
    assert_eq 130 "$?" "resume: interrupted run exits 130"
    assert_eq "$before" "$(md5sum <"$W/sdr.mkv")" "resume: original untouched"
    assert_ok "resume: block 1 kept" test -e "$W/.sdr.chunks/b0.done"
    shrink --block-seconds 5 "$W/sdr.mkv"
    assert_eq 0 "$RC" "resume: second run exit 0"
    assert_contains "$LOG" "resuming earlier work" "resume: resumed"
    assert_eq "$SDR_BASELINE_QS" "$(qs_of "$W/sdr.mkv")" "resume: same CQs as one run"
}

t_failed_check_keeps_blocks() {
    fixture sdr
    local before
    before=$(md5sum <"$W/sdr.mkv")
    MKV_SHRINK_DURATION_TOLERANCE=-1 shrink --block-seconds 5 "$W/sdr.mkv"
    assert_fail "failed check: run fails" test "$RC" -eq 0
    assert_contains "$LOG" "FAILED check: duration" "failed check: says why"
    assert_contains "$LOG" "the block work is kept" "failed check: says the work is kept"
    assert_eq "$before" "$(md5sum <"$W/sdr.mkv")" "failed check: original untouched"
    assert_ok "failed check: block work kept" test -e "$W/.sdr.chunks/b0.done"
    shrink --block-seconds 5 "$W/sdr.mkv"
    assert_eq 0 "$RC" "failed check: rerun exit 0"
    assert_contains "$LOG" "resuming earlier work" "failed check: rerun resumes"
    assert_fail "failed check: rerun encodes no block" grep -q "VMAF loss" "$W/log"
    assert_eq "$SDR_BASELINE_QS" "$(qs_of "$W/sdr.mkv")" "failed check: same CQs"
    assert_fail "failed check: folder gone after success" test -e "$W/.sdr.chunks"
}

# only_verdict DIR: the work folder holds the key and the verdict, nothing else.
only_verdict() { [ "$(ls -A -- "$1" | tr '\n' ' ')" = "key verdict " ]; }

t_verdict_saving() {
    fixture sdr
    # ffmpeg writes no bitrate; without one the saving is never checked.
    mkvpropedit --quiet --add-track-statistics-tags "$W/sdr.mkv"
    shrink --block-seconds 5 --min-saving 100 "$W/sdr.mkv"
    assert_eq 0 "$RC" "saving verdict: exit 0"
    assert_contains "$LOG" "skip: the video would come to" "saving verdict: skipped"
    assert_ok "saving verdict: only key and verdict kept" only_verdict "$W/.sdr.chunks"
    shrink --block-seconds 5 --min-saving 100 "$W/sdr.mkv"
    assert_contains "$LOG" "found by an earlier run" "saving verdict: rerun uses it"
    assert_fail "saving verdict: rerun scores nothing" grep -q "VMAF loss" "$W/log"
    assert_contains "$LOG" "skipped 1" "saving verdict: counted as skipped"
    shrink -n --block-seconds 5 --min-saving 100 "$W/sdr.mkv"
    assert_contains "$LOG" "would encode 0, skip 1" "saving verdict -n: skip"
    shrink --block-seconds 5 "$W/sdr.mkv"
    assert_eq 0 "$RC" "saving verdict: lower bar exit 0"
    assert_contains "$LOG" "encoded 1" "saving verdict: lower bar encodes it"
    assert_eq "$SDR_BASELINE_QS" "$(qs_of "$W/sdr.mkv")" "saving verdict: same CQs"
}

t_verdict_limits() {
    fixture sdr
    shrink --block-seconds 5 --max-loss 0.0001 "$W/sdr.mkv"
    assert_eq 0 "$RC" "limits verdict: exit 0"
    assert_contains "$LOG" "fails the limits even at CQ 4" "limits verdict: skipped at the floor"
    assert_contains "$LOG" "after 1 rescued (the most for 3 blocks)" "limits verdict: one block rescued, not the next"
    assert_ok "limits verdict: only key and verdict kept" only_verdict "$W/.sdr.chunks"
    shrink --block-seconds 5 --max-loss 0.0001 "$W/sdr.mkv"
    assert_contains "$LOG" "found by an earlier run" "limits verdict: rerun uses it"
    assert_fail "limits verdict: rerun scores nothing" grep -q "VMAF loss" "$W/log"
    shrink --block-seconds 5 "$W/sdr.mkv"
    assert_eq 0 "$RC" "limits verdict: other settings exit 0"
    assert_contains "$LOG" "encoded 1" "limits verdict: other settings analyse again"
    assert_eq "$SDR_BASELINE_QS" "$(qs_of "$W/sdr.mkv")" "limits verdict: same CQs"
}

# One block that fails even at CQ 4 gets the looser limits instead of costing
# the film; the tag says so. An interrupted rescue is taken up again.
t_rescue() {
    fixture sdr
    MKV_SHRINK_DURATION_TOLERANCE=-1 shrink --block-seconds 20 --max-loss 0.0001 "$W/sdr.mkv"
    assert_contains "$LOG" "fails even at CQ 4; rescue 1 of at most 1, with loss <= 3, worst 2 s <= 6" "rescue: said so"
    assert_contains "$LOG" "the block work is kept" "rescue: joined, work kept"
    local q
    q=$(cat "$W/.sdr.chunks/b0.done")
    assert_ok "rescue: a setting above CQ 4 ($q)" test "$q" -gt 4
    # As if stopped between the two searches.
    echo none >"$W/.sdr.chunks/b0.done"; rm -f -- "$W"/.sdr.chunks/b0.q*.mkc
    shrink --block-seconds 20 --max-loss 0.0001 "$W/sdr.mkv"
    assert_eq 0 "$RC" "rescue: resumed, exit 0"
    assert_contains "$(tag_of "$W/sdr.mkv")" "rescued blocks 1 (loss<=3 2s<=6)" "rescue: tag names the block"
    assert_eq "$q" "$(qs_of "$W/sdr.mkv")" "rescue: same CQ when resumed"
    cp -- "$CACHE/sdr.mkv" "$W/sdr.mkv"
    shrink --block-seconds 20 --max-loss 0.0001 --rescue-loss 0 "$W/sdr.mkv"
    assert_contains "$LOG" "block 1 fails the limits even at CQ 4; the original stays" "rescue: off with --rescue-loss 0"
}

t_sample_estimate() {
    sp() { (CE_SAMPLE_SECONDS=10; . "$HERE/../chunk-encode.sh"; ce_sample_plan "$1"); }
    assert_eq "9 3 0" "$(sp 6000) $(sp 300) $(sp 299)" "samples: 9 in a film, 3 in 5 min, none under that"
    # Loss x2 every 7 CQ, bytes halved: at CQ 14 loss 1.5 (the limit), 10 Mb/s.
    se() { printf '%s\n' '0 14 1.5 1 0 4 12500000 10' '0 7 0.75 1 0 4 25000000 10' |
        (CE_MAX_LOSS=1.5 CE_MAX_STRETCH_LOSS=5; . "$HERE/../chunk-encode.sh"; ce_sample_estimate 4 32 "$1" 6); }
    assert_eq "10000000 1.5 2500000" "$(se 10000000)" "samples: the bitrate where the limit is crossed"
    assert_eq "10000000 3 2500000" "$(se 5000000)" "samples: how much looser limits reach the target"
    assert_eq "10000000 none 2500000" "$(se 100000)" "samples: no limits reach the target"
}

# --flexible: limits raised only for a film that needs it, as far as it needs.
loss_of() { tag_of "$1" | sed -n 's/.*limits loss<=\([0-9.]*\) .*/\1/p'; }
t_flexible_unneeded() {
    fixture sdr
    mkvpropedit --quiet --add-track-statistics-tags "$W/sdr.mkv"
    shrink --block-seconds 5 --flexible "$W/sdr.mkv"
    assert_eq 0 "$RC" "flexible unneeded: exit 0"
    assert_eq 1.5 "$(loss_of "$W/sdr.mkv")" "flexible unneeded: the limits stay"
    assert_eq "$SDR_BASELINE_QS" "$(qs_of "$W/sdr.mkv")" "flexible unneeded: same CQs"
}
t_flexible() {
    fixture sdr
    mkvpropedit --quiet --add-track-statistics-tags "$W/sdr.mkv"
    cp -- "$W/sdr.mkv" "$W/src.mkv"
    shrink --block-seconds 5 --max-loss 0.1 --min-saving 70 "$W/sdr.mkv"
    assert_contains "$LOG" "skip: the video would come to" "flexible: without it the file is skipped"
    # Stopped at the last check, its work kept: the rerun finds the same limits.
    MKV_SHRINK_DURATION_TOLERANCE=-1 shrink --block-seconds 5 --max-loss 0.1 --min-saving 70 --flexible "$W/sdr.mkv"
    assert_contains "$LOG" "the blocks come out too big to save 70%; limits raised" "flexible: raised by the blocks"
    cp -- "$W/log" "$W/log1"
    shrink --block-seconds 5 --max-loss 0.1 --min-saving 70 --flexible "$W/sdr.mkv"
    assert_eq 0 "$RC" "flexible: resumed, exit 0"
    assert_contains "$LOG" "--flexible had set the limits" "flexible: the resume keeps the limits"
    assert_fail "flexible: the resume measures nothing" grep -q "VMAF loss" "$W/log"
    assert_contains "$(tag_of "$W/sdr.mkv")" "(flexible, from 0.1 and 5)" "flexible: the tag tells"
    # The first guess from so strict a limit is far too loose; 30 % of 2 Mb/s is ~0.64.
    assert_contains "$(cat "$W/log1")" "limits lowered to" "flexible: lowered again when more than needed"
    assert_ok "flexible: no looser than needed ($(loss_of "$W/sdr.mkv"))" awk -v l="$(loss_of "$W/sdr.mkv")" 'BEGIN { exit !(l > 0.1 && l < 2) }'
    shrink --block-seconds 5 --max-loss 0.1 --min-saving 99 --flexible "$W/src.mkv"
    assert_contains "$LOG" "even losing 5.8 points, under 99% less" "flexible: skipped at the last limit"
    shrink --block-seconds 5 --max-loss 0.1 --min-saving 99 --flexible "$W/src.mkv"
    assert_contains "$LOG" "found by an earlier run" "flexible: rerun uses the verdict"
}
t_flexible_samples() {
    fixture sdr
    mkvpropedit --quiet --add-track-statistics-tags "$W/sdr.mkv"
    CE_SAMPLE_SECONDS=0.5 shrink --block-seconds 5 --max-loss 0.1 --min-saving 50 --flexible "$W/sdr.mkv"
    assert_eq 0 "$RC" "flexible samples: exit 0"
    assert_contains "$LOG" "too big by the samples to save 50%; limits raised" "flexible samples: raised before the search"
    assert_contains "$LOG" "encoded 1" "flexible samples: encoded"
}
# A block that nothing passes, and no rescue left: raised too.
t_flexible_block() {
    fixture sdr
    # (Without a bitrate the saving is never checked.)
    mkvpropedit --quiet --add-track-statistics-tags "$W/sdr.mkv"
    shrink --block-seconds 5 --max-loss 0.0001 --rescue-loss 0 --flexible "$W/sdr.mkv"
    assert_eq 0 "$RC" "flexible block: exit 0"
    assert_contains "$LOG" "fails the limits even at CQ 4; limits raised" "flexible block: raised for it"
    assert_contains "$LOG" "encoded 1" "flexible block: encoded"
}

# Samples far from the saving asked for: skipped before the shot scan, and the
# rerun too; --no-sample and a lower --min-saving analyse the file.
t_sample_skip() {
    fixture sdr
    mkvpropedit --quiet --add-track-statistics-tags "$W/sdr.mkv"
    export CE_SAMPLE_SECONDS=0.5
    shrink --block-seconds 5 --min-saving 99 "$W/sdr.mkv"
    assert_eq 0 "$RC" "sample skip: exit 0"
    assert_contains "$LOG" "trying 4 samples" "sample skip: samples tried"
    assert_contains "$LOG" "skip: by its samples the video would come to" "sample skip: skipped"
    assert_fail "sample skip: no shot scan" grep -q "finding shot changes" "$W/log"
    assert_ok "sample skip: only key and verdict kept" only_verdict "$W/.sdr.chunks"
    shrink --block-seconds 5 --min-saving 99 "$W/sdr.mkv"
    assert_contains "$LOG" "found by an earlier run" "sample skip: rerun uses it"
    shrink --block-seconds 5 --min-saving 99 --no-sample "$W/sdr.mkv"
    assert_contains "$LOG" "block 3/3 ->" "sample skip: --no-sample analyses every block"
    rm -rf -- "$W/.sdr.chunks"
    shrink --block-seconds 5 --min-saving 99 "$W/sdr.mkv"
    shrink --block-seconds 5 "$W/sdr.mkv"
    unset CE_SAMPLE_SECONDS
    assert_eq 0 "$RC" "sample skip: lower bar exit 0"
    assert_contains "$LOG" "by the samples: ~" "sample skip: lower bar samples again"
    assert_contains "$LOG" "encoded 1" "sample skip: lower bar encodes it"
    assert_eq "$SDR_BASELINE_QS" "$(qs_of "$W/sdr.mkv")" "sample skip: samples do not change the CQs"
}

# A block that fails at CQ 10 but passes below it is kept, not the file
# skipped. One 20 s block; loss <= 0.0002 fails at CQ 10 (0.00026) and passes
# at CQ 8 and 9 (0.00015, 0.00012), measured on an RTX 5070 Ti. At CQ 9 the
# 360p clip comes out bigger than itself, so the run ends at the size check:
# what is tested is the choice, logged before the join.
t_below_cq10() {
    fixture sdr
    shrink --block-seconds 20 --max-loss 0.0002 "$W/sdr.mkv"
    assert_contains "$LOG" "CQ 10: VMAF loss" "below CQ 10: CQ 10 tried"
    assert_contains "$LOG" "block 1/1 -> CQ 9," "below CQ 10: CQ 9 chosen"
    assert_contains "$LOG" "joining 1 blocks" "below CQ 10: the block is joined"
    assert_fail "below CQ 10: not skipped" grep -q "fails the limits" "$W/log"
}

# Dynamic metadata (Dolby Vision, HDR10+) needs dovi_tool and hdr10plus_tool.
dyn_tools() {
    command -v dovi_tool >/dev/null && command -v hdr10plus_tool >/dev/null && return 0
    echo "    skipped: needs dovi_tool and hdr10plus_tool"; return 1
}
vjson_of() { ffprobe -v error -select_streams v:0 -show_streams -of json -- "$1" | jq -c '.streams[0]'; }
dv_of() { hdr_dv_record "$(vjson_of "$1")"; }
rpu_of() { hdr_dv_extract "$1" "$2" && hdr_dv_count "$2"; }
hp_count_of() { hdr_hdr10plus_extract "$1" "$W/hp-check.json" && hdr_hdr10plus_count "$W/hp-check.json"; }

t_dv_kept() {
    dyn_tools || return 0
    fixture dv81
    rpu_of "$W/dv81.mkv" "$W/src.rpu" >/dev/null
    shrink --hdr --block-seconds 5 "$W/dv81.mkv"
    assert_eq 0 "$RC" "dv kept: exit 0"
    assert_contains "$(tag_of "$W/dv81.mkv")" "HDR10, Dolby Vision 8.1 kept" "dv kept: tag"
    assert_eq "8 1 0" "$(dv_of "$W/dv81.mkv")" "dv kept: 8.1 record"
    assert_eq 240 "$(rpu_of "$W/dv81.mkv" "$W/out.rpu")" "dv kept: an RPU a frame"
    assert_ok "dv kept: the source's RPU, unchanged" cmp -s "$W/src.rpu" "$W/out.rpu"
    assert_eq 24/1 "$(jq -r .r_frame_rate <<<"$(vjson_of "$W/dv81.mkv")")" "dv kept: frame rate"
    assert_eq "" "$(find "$W" -name '*shrink-tmp*')" "dv kept: no work files left"
}

t_dv_fixed() {
    dyn_tools || return 0
    fixture dv81
    shrink --hdr --crf 30 "$W/dv81.mkv"
    assert_eq 0 "$RC" "dv --crf: exit 0"
    assert_eq "8 1 0" "$(dv_of "$W/dv81.mkv")" "dv --crf: 8.1 record"
    assert_eq 240 "$(rpu_of "$W/dv81.mkv" "$W/out.rpu")" "dv --crf: an RPU a frame"
}

t_dv_drop() {
    dyn_tools || return 0
    fixture dv-hdr10plus
    shrink --hdr --drop-dynamic --block-seconds 5 "$W/dv-hdr10plus.mkv"
    assert_eq 0 "$RC" "drop: exit 0"
    assert_contains "$(tag_of "$W/dv-hdr10plus.mkv")" "dropped dolbyvision and hdr10plus" "drop: tag"
    assert_eq "" "$(dv_of "$W/dv-hdr10plus.mkv")" "drop: no dv record"
    assert_fail "drop: no hdr10+" hp_count_of "$W/dv-hdr10plus.mkv"
}

t_dv_no_tool() {
    fixture dv81
    local before nopath
    before=$(md5sum <"$W/dv81.mkv")
    nopath=$(tr ':' '\n' <<<"$PATH" | grep -v '/\.cargo/bin$' | paste -sd:)
    if PATH=$nopath command -v dovi_tool >/dev/null; then echo "    skipped: dovi_tool is outside ~/.cargo/bin"; return 0; fi
    PATH=$nopath shrink --hdr --block-seconds 5 "$W/dv81.mkv"
    assert_eq 0 "$RC" "no tool: exit 0"
    assert_contains "$LOG" "keeping dolbyvision needs dovi_tool" "no tool: says what is missing"
    assert_contains "$LOG" "--drop-dynamic drops it" "no tool: says the way out"
    assert_eq "$before" "$(md5sum <"$W/dv81.mkv")" "no tool: original untouched"
}

t_hdr10plus_kept() {
    dyn_tools || return 0
    fixture hdr10plus
    shrink --hdr --block-seconds 5 "$W/hdr10plus.mkv"
    assert_eq 0 "$RC" "hdr10+: exit 0"
    assert_contains "$(tag_of "$W/hdr10plus.mkv")" "HDR10+ kept, Dolby Vision 8.1 from HDR10+" "hdr10+: tag"
    assert_eq 240 "$(hp_count_of "$W/hdr10plus.mkv")" "hdr10+: kept for every frame"
    assert_eq "8 1 0" "$(dv_of "$W/hdr10plus.mkv")" "hdr10+: dv 8.1 made from it"
    assert_eq 240 "$(rpu_of "$W/hdr10plus.mkv" "$W/out.rpu")" "hdr10+: an RPU a frame"
}

t_dv_and_hdr10plus() {
    dyn_tools || return 0
    fixture dv-hdr10plus
    rpu_of "$W/dv-hdr10plus.mkv" "$W/src.rpu" >/dev/null
    shrink --hdr --block-seconds 5 "$W/dv-hdr10plus.mkv"
    assert_eq 0 "$RC" "both: exit 0"
    assert_contains "$(tag_of "$W/dv-hdr10plus.mkv")" "HDR10+ kept, Dolby Vision 8.1 kept" "both: tag"
    rpu_of "$W/dv-hdr10plus.mkv" "$W/out.rpu" >/dev/null
    assert_ok "both: the source's RPU, not one made from HDR10+" cmp -s "$W/src.rpu" "$W/out.rpu"
    assert_eq 240 "$(hp_count_of "$W/dv-hdr10plus.mkv")" "both: hdr10+ for every frame"
}

t_dv_reuses_drop_work() {
    dyn_tools || return 0
    fixture dv81
    MKV_SHRINK_DURATION_TOLERANCE=-1 shrink --hdr --drop-dynamic --block-seconds 5 "$W/dv81.mkv"
    assert_contains "$LOG" "the block work is kept" "reuse: drop run kept its blocks"
    shrink --hdr --block-seconds 5 "$W/dv81.mkv"
    assert_eq 0 "$RC" "reuse: keep run exit 0"
    assert_contains "$LOG" "resuming earlier work" "reuse: resumed"
    assert_fail "reuse: no block encoded again" grep -q "VMAF loss" "$W/log"
    assert_eq "8 1 0" "$(dv_of "$W/dv81.mkv")" "reuse: dv kept"
}

t_skip_summary() {
    fixture sdr hdr10 hdr-ffv1
    shrink --block-seconds 5 "$W/sdr.mkv"
    assert_eq 0 "$RC" "summary: first run exit 0"
    shrink --block-seconds 5 "$W"
    assert_eq 0 "$RC" "summary: folder run exit 0"
    local tail_log
    tail_log=$(sed -n '/\] skipped:$/,$p' "$W/log")
    assert_contains "$tail_log" "  HDR (run with --hdr): 2" "summary: HDR files counted under their reason"
    assert_contains "$tail_log" "    $W/hdr10.mkv" "summary: HDR file listed"
    assert_contains "$tail_log" "    $W/hdr-ffv1.mkv" "summary: other HDR file listed"
    assert_contains "$tail_log" "  done already: 1" "summary: done files counted"
    case $tail_log in *"$W/sdr.mkv"*) assert_eq "not listed" "listed" "summary: done files not listed" ;;
        *) assert_eq ok ok "summary: done files not listed" ;; esac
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
