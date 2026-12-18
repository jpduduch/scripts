#!/usr/bin/env bash
#
# bench-measure.sh - times one mkv-shrink block's encode and its measuring,
# mode by mode, and keeps the score logs. A tool for the experiment in
# docs/superpowers/plans/2026-12-17-gpu-vmaf-experiment.md (is measuring on
# the GPU worth it?); mkv-shrink does not use it.
#
# Usage: lib/tests/bench-measure.sh [--hdr] [-t SECONDS] [--cq N[,N...]] [-o OUTDIR] SRC START
#   START       where the block starts: seconds, or [H:]MM:SS
#   --hdr       an HDR10 source: NVENC gets the HDR colour tags, VMAF the PU21
#               frames and CAMBI the PQ curve, as mkv-shrink --hdr does
#   -t SECONDS  block length (default 60)
#   --cq LIST   the NVENC CQ values encoded and scored (default 16,20,24,28)
#   -o OUTDIR   where the encodes, score logs and results.tsv go (default: a
#               new folder under $TMPDIR or /tmp)
# Environment:
#   FFMPEG_ENC    the ffmpeg that encodes (default ffmpeg; needs hevc_nvenc)
#   FFMPEG_SCORE  the ffmpeg that scores (default ffmpeg)
#   MODES         default "encode cpu-vmaf cpu-cambi cpu-both"
#   EVERY         score one frame in this many (default 3)
#   GPU_SUB       how the GPU modes score one frame in EVERY: post (default)
#                 scores every frame on the GPU and keeps every EVERY-th;
#                 lib passes n_subsample to libvmaf_cuda, whose motion score
#                 then changes from run to run (libvmaf 3.2.0, 97c395bc)
#
# Modes:
#   encode          one NVENC encode per CQ, timed (other modes encode first
#                   what is missing, untimed)
#   cpu-vmaf        VMAF alone (libvmaf), on the frames as mkv-shrink prepares them
#   cpu-cambi       CAMBI alone (libvmaf, no model), as mkv-shrink measures it
#   cpu-both        mkv-shrink's own ce_score (lib/chunk-encode.sh), on
#                   FFMPEG_SCORE (its CE_FFMPEG)
#   gpu-vmaf        VMAF on libvmaf_cuda: the cpu-vmaf frames, uploaded
#   gpu-vmaf-nvdec  VMAF on libvmaf_cuda, decoded and converted on the GPU
#                   (SDR only: skipped with --hdr)
#   hybrid          VMAF on libvmaf_cuda and CAMBI on libvmaf, one command:
#                   the candidate replacement for cpu-both
#   compare:A:B     per CQ, mode A's scores against mode B's (B the GPU side),
#                   from the run2 logs; A or B may be DIR/MODE, another OUTDIR's
#
# Each scoring mode scores the original against itself (self) and each CQ's
# encode, twice; the second run's time is reported, and both runs must give
# the same scores. Writes into OUTDIR enc.q<N>.mkv, <mode>.self.run<1|2>.json,
# <mode>.q<N>.run<1|2>.json and appends to results.tsv:
#   mode cq seconds frames vmaf_mean cambi_mean loss stretch same_both_runs [note]
#   compare A B cq max_abs_frame_diff mean_diff dloss dstretch verdict
# (compare: the largest per-frame VMAF difference, self and encode; B's mean
# minus A's; B's loss and worst-2-s loss minus A's; same when both are under
# 0.01 in size, stricter when B loses more, LOOSER when B loses less by 0.01
# or more: the GPU would pass an encode the CPU might fail.)
# loss and stretch as ce_try computes them: the points of VMAF lost against
# self, on average and over the worst 2 seconds. Exits non-zero when a log has
# not exactly one frame in EVERY, or a compare reads LOOSER.

set -uo pipefail
export LC_ALL=C

HERE=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")
LIB="$HERE/.."

die() { printf 'bench-measure: %s\n' "$*" >&2; exit 1; }
log() { printf '[bench] %s\n' "$*" >&2; }
# quiet CMD...: runs a command, its stderr kept in OUTDIR/cmd.log and shown
# only on failure (what ce_score expects of the caller's quiet).
quiet() {
    "$@" 2>"$OUT/cmd.log" && return 0
    tail -n 5 "$OUT/cmd.log" | sed 's/^/        /' >&2
    return 1
}
now() { date +%s.%N; }

# mkv-shrink.sh's NVENC_OPTS (above "if [ "$ENCODER" = nvenc ]"): keep the same.
NVENC_OPTS=(-preset p7 -tune hq -rc vbr -multipass fullres -spatial-aq 1
    -profile:v main10 -pix_fmt p010le -maxrate 150M -bufsize 300M)

HDR="" SECS=60 CQ_LIST=16,20,24,28 OUT=""
while [ $# -gt 0 ]; do
    case $1 in
        --hdr) HDR=1 ;;
        -t) SECS=${2:?-t wants seconds}; shift ;;
        --cq) CQ_LIST=${2:?--cq wants a list}; shift ;;
        -o) OUT=${2:?-o wants a folder}; shift ;;
        -h|--help) sed -n '3,/^$/{s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"; exit 0 ;;
        -*) die "unknown option $1" ;;
        *) break ;;
    esac
    shift
done
[ $# -eq 2 ] || die "usage: bench-measure.sh [--hdr] [-t SECONDS] [--cq N[,N...]] [-o OUTDIR] SRC START"
SRC=$1
START=$(awk -v s="$2" 'BEGIN { n = split(s, p, ":"); t = 0; for (i = 1; i <= n; i++) t = t * 60 + p[i]; print t }')
: "${FFMPEG_ENC:=ffmpeg}" "${FFMPEG_SCORE:=ffmpeg}" "${EVERY:=3}"
: "${MODES:=encode cpu-vmaf cpu-cambi cpu-both}" "${GPU_SUB:=post}"
IFS=, read -ra CQS <<<"$CQ_LIST"
[ -f "$SRC" ] || die "no such file: $SRC"
[[ $SECS =~ ^[0-9]+([.][0-9]+)?$ ]] || die "-t wants seconds"
[[ $EVERY =~ ^[1-9][0-9]*$ ]] || die "EVERY wants a whole number"
case $GPU_SUB in post|lib) ;; *) die "GPU_SUB is post or lib" ;; esac
for q in "${CQS[@]}"; do [[ $q =~ ^[0-9]+$ ]] || die "--cq wants whole numbers"; done
command -v jq >/dev/null || die "needs jq"

if [ -z "$OUT" ]; then OUT=$(mktemp -d "${TMPDIR:-/tmp}/bench-measure.XXXXXX") || exit 1; fi
mkdir -p -- "$OUT" || exit 1
OUT=$(realpath -- "$OUT")
# Logs are written inside the filter graph, where a comma, colon or quote in
# the path would break it: first to a work folder with a plain name.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/bench-work.XXXXXX") || exit 1
case $WORK in *[!A-Za-z0-9/._-]*) rmdir -- "$WORK"; WORK=$(mktemp -d /tmp/bench-work.XXXXXX) || exit 1 ;; esac
trap 'rm -rf -- "$WORK"' EXIT

# --------------------------------------------------------------- the block

VJSON=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate,height -of json -- "$SRC" |
    jq -c '.streams[0]') || die "ffprobe cannot read $SRC"
FPS=$(jq -r '.r_frame_rate | split("/") | map(tonumber) | if length == 2 then .[0] / .[1] else .[0] end' <<<"$VJSON")
VHEIGHT=$(jq -r '.height' <<<"$VJSON")
LEN=$(awk -v s="$SECS" -v f="$FPS" 'BEGIN { printf "%d", s * f + 0.5 }')
WANT=$(( (LEN + EVERY - 1) / EVERY ))
THREADS=$(nproc)
MODEL=""
[ "$VHEIGHT" -le 1440 ] || MODEL="model='version=vmaf_4k_v0.6.1':"
if awk -v s="$START" 'BEGIN { exit !(s > 0) }'; then IN=(-ss "$START" -i "$SRC"); else IN=(-i "$SRC"); fi
CUT="trim=end_frame=$LEN,setpts=N/FRAME_RATE/TB"
# The stretch window, as ce_try: CE_STRETCH_SECONDS (2) of scored frames.
WIN=$(awk -v f="$FPS" -v m="$EVERY" 'BEGIN { w = int(f * 2 / m + 0.5); print (w < 1 ? 1 : w) }')

# shellcheck source=lib/hdr.sh
. "$LIB/hdr.sh"
# shellcheck source=lib/chunk-encode.sh
. "$LIB/chunk-encode.sh"
ENC_EXTRA=()
if [ -n "$HDR" ]; then
    PREP=$(hdr_pu21_prep) CAMBI_FEATURE="feature='name=cambi\\:eotf=pq'" CAMBI_PREP=format=yuv420p10le
    # libvmaf_cuda takes yuv420p and yuv444p16 only: the 10-bit PU21 frames
    # are widened (VMAF reads luma only; PU21 sets chroma flat).
    GPU_PREP="$PREP,format=yuv444p16"
    ENC_EXTRA=("${HDR_NVENC_ARGS[@]}")
else
    # As ce_score measures SDR: CAMBI on the same yuv420p frames as VMAF.
    PREP=format=yuv420p CAMBI_FEATURE=feature=name=cambi CAMBI_PREP=format=yuv420p GPU_PREP=format=yuv420p
fi
# What set_encoder (mkv-shrink.sh) and ce_block set, for ce_score.
CE_LEN=$LEN CE_IN=("${IN[@]}") CE_MEASURE_EVERY=$EVERY CE_SCORE_PREP=$PREP
if [ -n "$HDR" ]; then CE_CAMBI_EOTF=pq; else CE_CAMBI_EOTF=""; fi

TSV="$OUT/results.tsv"
[ -s "$TSV" ] || printf 'mode\tcq\tseconds\tframes\tvmaf_mean\tcambi_mean\tloss\tstretch\tsame_both_runs\tnote\n' >"$TSV"
log "$SRC from ${START}s: $LEN frames at $FPS fps, ${VHEIGHT} lines${HDR:+, HDR}; scoring 1 in $EVERY ($WANT frames); into $OUT"

# ------------------------------------------------------------------ encodes

# encode Q: block at CQ Q into enc.q<Q>.mkv, checked to have LEN frames.
encode() {
    local enc="$OUT/enc.q$1.mkv" n
    quiet "$FFMPEG_ENC" -nostdin -v error -y "${IN[@]}" -map 0:v:0 -frames:v "$LEN" \
        -c:v hevc_nvenc "${NVENC_OPTS[@]}" -cq "$1" -b:v 0 "${ENC_EXTRA[@]}" -f matroska "$enc.tmp" ||
        { rm -f -- "$enc.tmp"; die "encode: CQ $1 failed"; }
    n=$(ffprobe -v error -count_packets -select_streams v:0 -show_entries stream=nb_read_packets -of json -- "$enc.tmp" |
        jq -r '.streams[0].nb_read_packets')
    [ "$n" = "$LEN" ] || { rm -f -- "$enc.tmp"; die "encode: CQ $1 has $n frames, the block $LEN"; }
    mv -- "$enc.tmp" "$enc"
}

mode_encode() {
    local q t0 t1
    for q in "${CQS[@]}"; do
        t0=$(now); encode "$q"; t1=$(now)
        printf 'encode\t%s\t%.2f\t%s\t-\t-\t-\t-\t-\t\n' "$q" "$(awk -v a="$t0" -v b="$t1" 'BEGIN { print b - a }')" "$LEN" >>"$TSV"
        log "encode CQ $q: $(tail -n 1 "$TSV" | cut -f3) s"
    done
}

# ------------------------------------------------------------------ scoring
# score_<mode> DIST JSON: DIST (a file, or "" for the original itself)
# against the block, log into JSON. Distorted first, as ce_score.

dist_in() { if [ -n "$1" ]; then D_IN=(-i "$1"); else D_IN=("${IN[@]}"); fi; }

# lavfi GRAPH JSON [LOG2]: runs FFMPEG_SCORE on DIST and the block with GRAPH,
# whose libvmaf log(s) go to WORK/v.json (and WORK/c.json); moved to JSON.
lavfi() {
    local -a maps=()
    [ -z "${3:-}" ] || maps=(-map '[o1]' -map '[o2]')
    rm -f -- "$WORK"/*.json
    quiet "$FFMPEG_SCORE" -nostdin -v error "${GPU_INIT[@]}" "${D_IN[@]}" "${IN[@]}" -lavfi "$1" "${maps[@]}" -f null - || return 1
    if [ -n "${KEEP_EVERY:-}" ]; then
        keep_every "$WORK/v.json" >"$WORK/k.json" && mv -- "$WORK/k.json" "$WORK/v.json" || return 1
    fi
    if [ -n "${3:-}" ]; then merge_cambi "$WORK/v.json" "$WORK/c.json" "$2"; else mv -- "$WORK/v.json" "$2"; fi
}
GPU_INIT=()

# keep_every JSON: the log with only the frames libvmaf's n_subsample=EVERY
# would have scored (index 0, EVERY, 2 EVERY...), and its pooled metrics
# computed again from them as libvmaf pools (harmonic mean included).
keep_every() {
    jq --argjson n "$EVERY" '.frames |= [.[] | select(.frameNum % $n == 0)]
        | .frames as $f
        | .pooled_metrics |= with_entries(.key as $k | .value = ([$f[].metrics[$k]] as $v
            | {min: ($v | min), max: ($v | max), mean: (($v | add) / ($v | length)),
               harmonic_mean: (($v | length) / ([$v[] | 1 / (. + 1)] | add) - 1)}))' "$1"
}

# merge_cambi VMAF_JSON CAMBI_JSON OUT: VMAF's log with CAMBI's added, as
# ce_score merges its two passes. (libvmaf 3.2 names CAMBI with the PQ curve
# cambi_eotf_pq; 3.0 calls it cambi: either is taken, written as cambi.)
merge_cambi() {
    jq --slurpfile c "$2" 'def cam: to_entries | map(select(.key | startswith("cambi"))) | .[0].value;
        .pooled_metrics.cambi = ($c[0].pooled_metrics | cam)
        | .frames |= [range(length) as $i | .[$i] | .metrics.cambi = ($c[0].frames[$i].metrics | cam)]' "$1" >"$3"
}

score_cpu_vmaf() {
    dist_in "$1"
    lavfi "[0:v]$CUT,${PREP}[d];[1:v]$CUT,${PREP}[r];[d][r]libvmaf=${MODEL}n_threads=$THREADS:n_subsample=$EVERY:log_fmt=json:log_path=$WORK/v.json" "$2"
}

score_cpu_cambi() {
    dist_in "$1"
    lavfi "[0:v]$CUT,${CAMBI_PREP}[d];[1:v]$CUT,${CAMBI_PREP}[r];[d][r]libvmaf=model='':n_threads=$THREADS:n_subsample=$EVERY:$CAMBI_FEATURE:log_fmt=json:log_path=$WORK/v.json" "$2"
}

score_cpu_both() {
    CE_FFMPEG=$FFMPEG_SCORE ce_score "$1" "$2"
}

GPU=(-init_hw_device cuda=gpu -filter_hw_device gpu)

# vmaf_cuda LOG: the libvmaf_cuda filter (see GPU_SUB at the top).
vmaf_cuda() {
    if [ "$GPU_SUB" = lib ]; then
        printf 'libvmaf_cuda=%sn_subsample=%s:log_fmt=json:log_path=%s' "$MODEL" "$EVERY" "$1"
    else
        printf 'libvmaf_cuda=%slog_fmt=json:log_path=%s' "$MODEL" "$1"
    fi
}
if [ "$GPU_SUB" = post ] && [ "$EVERY" -gt 1 ]; then GPU_KEEP=1; else GPU_KEEP=""; fi

score_gpu_vmaf() {
    local -a GPU_INIT=("${GPU[@]}")
    local KEEP_EVERY=$GPU_KEEP
    dist_in "$1"
    lavfi "[0:v]$CUT,${GPU_PREP},hwupload_cuda[d];[1:v]$CUT,${GPU_PREP},hwupload_cuda[r];[d][r]$(vmaf_cuda "$WORK/v.json")" "$2"
}

# Decoded by NVDEC into GPU memory, cut there, converted by scale_cuda (as
# NVIDIA's example does): nothing goes through the CPU.
score_gpu_vmaf_nvdec() {
    local -a GPU_INIT=("${GPU[@]}") hw=(-hwaccel cuda -hwaccel_output_format cuda) IN=("${IN[@]}")
    local KEEP_EVERY=$GPU_KEEP
    IN=("${hw[@]}" "${IN[@]}")
    if [ -n "$1" ]; then D_IN=("${hw[@]}" -i "$1"); else D_IN=("${IN[@]}"); fi
    lavfi "[0:v]$CUT,scale_cuda=format=yuv420p[d];[1:v]$CUT,scale_cuda=format=yuv420p[r];[d][r]$(vmaf_cuda "$WORK/v.json")" "$2"
}

# One decode of each side, split: VMAF on the GPU, CAMBI on the CPU exactly
# as cpu-cambi; the two logs merged as ce_score merges its two passes.
score_hybrid() {
    local -a GPU_INIT=("${GPU[@]}")
    local KEEP_EVERY=$GPU_KEEP
    dist_in "$1"
    lavfi "[0:v]$CUT,split[d0][d1];[1:v]$CUT,split[r0][r1];[d0]${GPU_PREP},hwupload_cuda[d];[r0]${GPU_PREP},hwupload_cuda[r];[d][r]$(vmaf_cuda "$WORK/v.json")[o1];[d1]${CAMBI_PREP}[dc];[r1]${CAMBI_PREP}[rc];[dc][rc]libvmaf=model='':n_threads=$THREADS:n_subsample=$EVERY:$CAMBI_FEATURE:log_fmt=json:log_path=$WORK/c.json[o2]" "$2" two
}

# ------------------------------------------------------------------ results

jnum() { jq -r "$2 // \"-\"" "$1"; }

# loss_stretch SELF_JSON JSON: "loss stretch", as ce_try.
loss_stretch() {
    local loss stretch
    loss=$(jq -n --slurpfile s "$1" --slurpfile e "$2" '$s[0].pooled_metrics.vmaf.mean - $e[0].pooled_metrics.vmaf.mean')
    stretch=$(jq -s '.[0].frames as $s | .[1].frames as $e
        | range(0; [($s | length), ($e | length)] | min) | $s[.].metrics.vmaf - $e[.].metrics.vmaf' "$1" "$2" |
        awk -v w="$WIN" '{ v[NR] = $1 }
            END { if (NR < w) w = NR; s = 0; best = -1e9
                  for (i = 1; i <= NR; i++) { s += v[i]; if (i > w) s -= v[i - w]
                      if (i >= w && s / w > best) best = s / w }
                  print (NR ? best : 0) }')
    printf '%.4f %.4f\n' "$loss" "$stretch"
}

# check_frames MODE JSON: exactly one frame in EVERY was scored.
check_frames() {
    local got
    got=$(jq '.frames | length' "$2")
    [ "$got" = "$WANT" ] || die "$1: $(basename -- "$2") has $got frames, expected $WANT"
}

# side SPEC: "DIR MODE" of a compare side, MODE or DIR/MODE.
side() { case $1 in */*) printf '%s\n%s\n' "${1%/*}" "${1##*/}" ;; *) printf '%s\n%s\n' "$OUT" "$1" ;; esac; }

# compare A B: one line per CQ (see the top); LOOSER set when any reads so.
compare() {
    local ad am bd bm q as ae bs be ma mb la lb dl ds v f
    { read -r ad; read -r am; } < <(side "$1")
    { read -r bd; read -r bm; } < <(side "$2")
    for q in "${CQS[@]}"; do
        as="$ad/$am.self.run2.json" ae="$ad/$am.q$q.run2.json"
        bs="$bd/$bm.self.run2.json" be="$bd/$bm.q$q.run2.json"
        for f in "$as" "$ae" "$bs" "$be"; do [ -s "$f" ] || die "compare: no $f"; done
        [ "$(jq '.frames | length' "$ae")" = "$(jq '.frames | length' "$be")" ] ||
            die "compare $1 $2: CQ $q was scored on different frames"
        ma=$(jq -n --slurpfile as "$as" --slurpfile ae "$ae" --slurpfile bs "$bs" --slurpfile be "$be" '
            def d($x; $y): [range(0; [($x | length), ($y | length)] | min) as $i
                | ($x[$i].metrics.vmaf - $y[$i].metrics.vmaf) | fabs];
            (d($as[0].frames; $bs[0].frames) + d($ae[0].frames; $be[0].frames)) | max')
        mb=$(jq -n --slurpfile a "$ae" --slurpfile b "$be" '$b[0].pooled_metrics.vmaf.mean - $a[0].pooled_metrics.vmaf.mean')
        la=$(loss_stretch "$as" "$ae") lb=$(loss_stretch "$bs" "$be")
        dl=$(awk -v a="${la% *}" -v b="${lb% *}" 'BEGIN { printf "%.4f", b - a }')
        ds=$(awk -v a="${la#* }" -v b="${lb#* }" 'BEGIN { printf "%.4f", b - a }')
        v=$(awk -v l="$dl" -v s="$ds" 'BEGIN {
            if (l <= -0.01 || s <= -0.01) print "LOOSER"
            else if (l >= 0.01 || s >= 0.01) print "stricter"
            else print "same" }')
        [ "$v" != LOOSER ] || LOOSER=1
        printf 'compare\t%s\t%s\t%s\t%.4f\t%.4f\t%s\t%s\t%s\n' "$1" "$2" "$q" "$ma" "$mb" "$dl" "$ds" "$v" >>"$TSV"
        log "$(tail -n 1 "$TSV" | tr '\t' ' ')"
    done
}
LOOSER=

same_runs() {
    if [ "$(jq -S '{frames, pooled_metrics}' "$1")" = "$(jq -S '{frames, pooled_metrics}' "$2")" ]; then echo yes; else echo no; fi
}

# score_mode MODE: self and every CQ, twice each; a results line each.
score_mode() {
    local md=$1 fn="score_${1//-/_}" tgt name dist run t0 t1 secs j1 j2 vmaf cambi ls loss stretch
    declare -F "$fn" >/dev/null || die "unknown mode $md"
    if [ "$md" = gpu-vmaf-nvdec ] && [ -n "$HDR" ]; then log "$md: SDR only, skipped"; return 0; fi
    for tgt in self "${CQS[@]}"; do
        if [ "$tgt" = self ]; then name=self dist=""; else name=q$tgt dist="$OUT/enc.q$tgt.mkv"; fi
        [ -z "$dist" ] || [ -s "$dist" ] || encode "$tgt"
        for run in 1 2; do
            t0=$(now)
            "$fn" "$dist" "$OUT/$md.$name.run$run.json" || die "$md: scoring $name failed"
            t1=$(now)
            check_frames "$md" "$OUT/$md.$name.run$run.json"
        done
        secs=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", b - a }')
        j1="$OUT/$md.$name.run1.json" j2="$OUT/$md.$name.run2.json"
        vmaf=$(jnum "$j2" .pooled_metrics.vmaf.mean) cambi=$(jnum "$j2" .pooled_metrics.cambi.mean)
        [ "$vmaf" = - ] || vmaf=$(printf '%.4f' "$vmaf")
        [ "$cambi" = - ] || cambi=$(printf '%.4f' "$cambi")
        loss=- stretch=-
        if [ "$tgt" != self ] && [ "$vmaf" != - ]; then
            ls=$(loss_stretch "$OUT/$md.self.run2.json" "$j2"); loss=${ls% *} stretch=${ls#* }
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$md" "${tgt}" "$secs" "$(jq '.frames | length' "$j2")" \
            "$vmaf" "$cambi" "$loss" "$stretch" "$(same_runs "$j1" "$j2")" "$(case $md in gpu-*|hybrid) echo "sub=$GPU_SUB" ;; esac)" >>"$TSV"
        log "$(tail -n 1 "$TSV" | tr '\t' ' ')"
    done
}

# ------------------------------------------------------------------ main

for md in $MODES; do
    case $md in
        encode) mode_encode ;;
        compare:*:*) m=${md#compare:}; compare "${m%%:*}" "${m#*:}" ;;
        *) score_mode "$md" ;;
    esac
done
log "done: $TSV"
[ -z "$LOOSER" ] || die "a compare reads LOOSER: the GPU would pass encodes the CPU might fail"
