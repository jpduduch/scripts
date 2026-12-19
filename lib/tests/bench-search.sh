#!/usr/bin/env bash
#
# bench-search.sh - replays mkv-shrink's CQ search, and others, on real
# blocks: how many tries each needs and which CQ it chooses. A tool for the
# experiment in docs/superpowers/plans/2026-12-19-search-speed-experiment.md;
# mkv-shrink does not use it.
#
# Usage: lib/tests/bench-search.sh [--hdr] [--blocks FIRST-LAST] [--overlap] -o OUTDIR SRC
#        lib/tests/bench-search.sh --replay CHUNKS_DIR
#   --hdr        an HDR10 source, measured as mkv-shrink --hdr does
#   --blocks     1-based block range (default: every block)
#   --overlap    also time, per block, the first encode run at the same time
#                as the block's self-score (the original against itself)
#   -o OUTDIR    the work (OUTDIR/.NAME.chunks) and results.tsv; kept, so a
#                rerun reuses every try already measured
#   --replay DIR the current search, on an mkv-shrink work folder's .res
#                files: checks this file's copy of ce_search against what
#                mkv-shrink chose (b<I>.done), measuring nothing
#
# Every try is mkv-shrink's own: ce_encode and ce_try (lib/chunk-encode.sh),
# the script's NVENC options and default limits, CQ 4-32, first block at 20.
# A try is measured once and cached (b<I>.q<Q>.res, its times in .t; the
# encode is deleted after scoring), and every strategy reads the cache: each
# counts the tries it asked for, whoever measured them first.
#
# results.tsv, one line per block and strategy:
#   block strategy tries chosen bytes cqs_tried
# and per block: block self self_seconds; block try CQ encode_s score_s;
# with --overlap: block overlap encode_alone_s self_alone_s together_s.

set -uo pipefail
export LC_ALL=C

HERE=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")
LIB="$HERE/.."

die() { printf 'bench-search: %s\n' "$*" >&2; exit 1; }
log() { printf '[bench] %s\n' "$*" >&2; }
quiet() {
    "$@" 2>"$TMPDIR/cmd.log" && return 0
    tail -n 5 "$TMPDIR/cmd.log" | sed 's/^/        /' >&2
    return 1
}
now() { date +%s.%N; }
ce_quality_args() { printf '%s\n' -cq "$1" -b:v 0; }

# mkv-shrink.sh's settings (NVENC_OPTS, Q_MIN/Q_MAX/Q_START, the limits): keep the same.
NVENC_OPTS=(-preset p7 -tune hq -rc vbr -multipass fullres -spatial-aq 1
    -profile:v main10 -pix_fmt p010le -maxrate 150M -bufsize 300M)
Q_MIN=4 Q_MAX=32 Q_START=20
CE_MAX_LOSS=1.5 CE_MAX_STRETCH_LOSS=5 CE_CAMBI_MAX=4 CE_CAMBI_MARGIN=0.5 CE_MEASURE_EVERY=3
BLOCK_SECONDS=60

HDR="" RANGE="" OVERLAP="" OUT="" REPLAY=""
while [ $# -gt 0 ]; do
    case $1 in
        --hdr) HDR=1 ;;
        --blocks) RANGE=${2:?--blocks wants FIRST-LAST}; shift ;;
        --overlap) OVERLAP=1 ;;
        -o) OUT=${2:?-o wants a folder}; shift ;;
        --replay) REPLAY=${2:?--replay wants a folder}; shift ;;
        -h|--help) sed -n '3,/^$/{s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"; exit 0 ;;
        -*) die "unknown option $1" ;;
        *) break ;;
    esac
    shift
done

# ------------------------------------------------------------ the strategies
# Each: STRATEGY I PREV -> CHOSEN (a CQ, or "none") and TRIED (the CQs it
# asked for, in order). They read tries through try_res, which measures on a
# cache miss (or, in --replay, fails).

# res_field I Q N: field N of the try's result (1 pass|fail ... 6 bytes).
res_field() { awk -v f="$3" '{ print $f }' "$CE_DIR/b$1.q$2.res"; }
# ratio I Q: how far the try is from its limits; pass is ratio <= 1 (all three
# limits, as ce_try decides: the largest of loss/limit, stretch/limit,
# cambi/its limit).
ratio() {
    awk -v ml="$CE_MAX_LOSS" -v ms="$CE_MAX_STRETCH_LOSS" '{
        r = $2 / ml; s = $3 / ms; c = $4 / $5
        if (s > r) r = s; if (c > r) r = c; printf "%.6f\n", r }' "$CE_DIR/b$1.q$2.res"
}
# ask I Q: the try, measured if need be; appends Q to TRIED; 0 if it passes.
ask() {
    try_res "$1" "$2" || die "block $(($1 + 1)) CQ $2: no result"
    TRIED+=("$2")
    [ "$(res_field "$1" "$2" 1)" = pass ]
}

# The current search: lib/chunk-encode.sh's ce_search, without its logging
# and clean-up. Keep the same.
s_current() {
    local i=$1 q=$2 min=$Q_MIN max=$Q_MAX pass="" fail="" n
    TRIED=()
    [ "$q" -ge "$min" ] || q=$min
    [ "$q" -le "$max" ] || q=$max
    if ask "$i" "$q"; then
        pass=$q; n=$((q + 2))
        while [ "$n" -le "$max" ]; do
            if ask "$i" "$n"; then pass=$n; n=$((n + 2)); else fail=$n; break; fi
        done
    else
        fail=$q; n=$((q - 2))
        while [ "$n" -ge "$min" ]; do
            if ask "$i" "$n"; then pass=$n; break; else fail=$n; n=$((n - 2)); fi
        done
        if [ -z "$pass" ] && [ "$n" -lt "$min" ] && [ "$fail" -gt "$min" ]; then
            ask "$i" "$min" && pass=$min
        fi
    fi
    if [ -n "$pass" ] && [ -n "$fail" ] && [ $((fail - pass)) -eq 2 ]; then
        ask "$i" "$((pass + 1))" && pass=$((pass + 1))
    fi
    CHOSEN=${pass:-none}
}

# Binary search over Q_MIN..Q_MAX for the highest CQ that passes; no warm start.
s_binary() {
    local i=$1 lo=$Q_MIN hi=$Q_MAX mid best=""
    TRIED=()
    while [ "$lo" -le "$hi" ]; do
        mid=$(((lo + hi) / 2))
        if ask "$i" "$mid"; then best=$mid; lo=$((mid + 1)); else hi=$((mid - 1)); fi
    done
    CHOSEN=${best:-none}
}

# Secant search: from the previous block's CQ, predict where the ratio crosses
# 1 (a straight line, on log(ratio), through the two tries nearest the
# crossing; the first step uses the slope the previous block ended with), try
# the CQ just below the crossing, and stop once a pass sits next to a fail (or
# at the ends).
SECANT_SLOPE=0.2           # log(ratio) per CQ, until a block has measured its own
s_secant() {
    local i=$1 q=$2 P F guess k qa qb ra rb
    local -A R=() OK=()
    TRIED=()
    [ "$q" -ge "$Q_MIN" ] || q=$Q_MIN
    [ "$q" -le "$Q_MAX" ] || q=$Q_MAX
    while :; do
        if ask "$i" "$q"; then OK[$q]=1; else OK[$q]=0; fi
        R[$q]=$(ratio "$i" "$q")
        # P: the highest pass; F: the lowest fail above it (scores are not
        # always in order, so both are worked out from every try).
        P="" F=""
        for k in "${!OK[@]}"; do [ "${OK[$k]}" = 1 ] && { [ -z "$P" ] || [ "$k" -gt "$P" ]; } && P=$k; done
        for k in "${!OK[@]}"; do
            [ "${OK[$k]}" = 0 ] && { [ -z "$P" ] || [ "$k" -gt "$P" ]; } && { [ -z "$F" ] || [ "$k" -lt "$F" ]; } && F=$k
        done
        # Done: a pass next to a fail, a pass at the top, or a fail at the bottom.
        if [ -n "$P" ] && { [ "$P" -eq "$Q_MAX" ] || { [ -n "$F" ] && [ "$F" -eq $((P + 1)) ]; }; }; then break; fi
        if [ -z "$P" ] && [ "$F" = "$Q_MIN" ]; then break; fi
        # The line through the two tries nearest the crossing: the bracket
        # when there is one, else the last try and the one nearest it.
        if [ -n "$P" ] && [ -n "$F" ]; then qa=$P qb=$F
        else
            qa=$q qb=""
            for k in "${!R[@]}"; do
                [ "$k" -eq "$q" ] && continue
                if [ -z "$qb" ] || [ $(( (k - q) * (k - q) )) -lt $(( (qb - q) * (qb - q) )) ]; then qb=$k; fi
            done
        fi
        ra=${R[$qa]} rb=${qb:+${R[$qb]}}
        # On log(ratio), which rises nearly evenly with CQ (ratio itself
        # bends upwards); at most 8 CQ from qa in one step.
        guess=$(awk -v qa="$qa" -v qb="$qb" -v ra="$ra" -v rb="$rb" -v s="$SECANT_SLOPE" 'BEGIN {
            la = log(ra > 0.01 ? ra : 0.01); sl = s
            if (qb != "") { lb = log(rb > 0.01 ? rb : 0.01); d = (lb - la) / (qb - qa); if (d > 0.01) sl = d }
            g = qa - la / sl
            if (g > qa + 8) g = qa + 8; if (g < qa - 8) g = qa - 8
            # The CQ just below the crossing (towards passing).
            f = int(g); if (f > g) f--; print f }')
        # Inside the bracket and the range, and not tried yet.
        [ -z "$P" ] || [ "$guess" -gt "$P" ] || guess=$((P + 1))
        [ -z "$F" ] || [ "$guess" -lt "$F" ] || guess=$((F - 1))
        [ "$guess" -ge "$Q_MIN" ] || guess=$Q_MIN
        [ "$guess" -le "$Q_MAX" ] || guess=$Q_MAX
        while [ -n "${R[$guess]:-}" ]; do
            if [ -n "$P" ] && [ "$guess" -le "$P" ]; then guess=$((guess + 1)); else guess=$((guess - 1)); fi
            [ "$guess" -ge "$Q_MIN" ] && [ "$guess" -le "$Q_MAX" ] || die "secant: no CQ left to try in block $(($1 + 1))"
        done
        q=$guess
    done
    # The slope this block measured (first to last try by CQ), for the next block's first step.
    if [ ${#R[@]} -ge 2 ]; then
        SECANT_SLOPE=$(for k in "${!R[@]}"; do echo "$k ${R[$k]}"; done | sort -n |
            awk -v s="$SECANT_SLOPE" '{ q[NR] = $1; r[NR] = log($2 > 0.01 ? $2 : 0.01) } END {
                sl = (r[NR] - r[1]) / (q[NR] - q[1]); printf "%.6f\n", (sl > 0.01 ? sl : s) }')
    fi
    CHOSEN=${P:-none}
}

STRATEGIES=(current binary secant)

# ------------------------------------------------------------------ replay

if [ -n "$REPLAY" ]; then
    CE_DIR=$REPLAY
    try_res() { [ -s "$CE_DIR/b$1.q$2.res" ]; }
    prev=$Q_START bad=0 i=0
    while [ -s "$CE_DIR/b$i.done" ]; do
        s_current "$i" "$prev"
        want=$(cat -- "$CE_DIR/b$i.done")
        have=$(cd -- "$CE_DIR" && ls b$i.q*.res | sed 's/.*\.q\([0-9]*\)\.res/\1/' | sort -n | tr '\n' ' ')
        tried=$(printf '%s\n' "${TRIED[@]}" | sort -n | tr '\n' ' ')
        if [ "$CHOSEN" = "$want" ] && [ "$tried" = "$have" ]; then
            log "block $((i + 1)): CQ $CHOSEN, tries ${TRIED[*]}: same as mkv-shrink"
        else
            log "block $((i + 1)): chose $CHOSEN (mkv-shrink $want), tried $tried(mkv-shrink $have): DIFFERENT"
            bad=1
        fi
        [ "$CHOSEN" = none ] || prev=$CHOSEN
        i=$((i + 1))
    done
    [ "$i" -gt 0 ] || die "no b<I>.done in $CE_DIR"
    exit "$bad"
fi

# --------------------------------------------------------------- measuring

[ $# -eq 1 ] || die "usage: bench-search.sh [--hdr] [--blocks FIRST-LAST] [--overlap] -o OUTDIR SRC"
[ -n "$OUT" ] || die "-o OUTDIR is needed"
SRC=$(realpath -- "$1")
[ -f "$SRC" ] || die "no such file: $1"
command -v jq >/dev/null || die "needs jq"
mkdir -p -- "$OUT" || exit 1
OUT=$(realpath -- "$OUT")
TMPDIR=$(mktemp -d /tmp/bench-search.XXXXXX) || exit 1
export TMPDIR
trap 'rm -rf -- "$TMPDIR"' EXIT

THREADS=$(nproc)
# JSON, not csv: csv output can carry a trailing comma ("2160,") from side data.
VHEIGHT=$(ffprobe -v error -select_streams v:0 -show_entries stream=height -of json -- "$SRC" | jq -r '.streams[0].height // 0')
# shellcheck source=lib/hdr.sh
. "$LIB/hdr.sh"
CE_ENC_CODEC=hevc_nvenc CE_ENC_OPTS=("${NVENC_OPTS[@]}")
if [ -n "$HDR" ]; then
    CE_ENC_OPTS+=("${HDR_NVENC_ARGS[@]}") CE_SCORE_PREP=$(hdr_pu21_prep) CE_CAMBI_EOTF=pq
else
    CE_SCORE_PREP=format=yuv420p CE_CAMBI_EOTF=""
fi
# shellcheck source=lib/chunk-encode.sh
. "$LIB/chunk-encode.sh"

ce_open "$SRC" "bench-search ${HDR:+hdr }${CE_ENC_OPTS[*]} $CE_SCORE_PREP" "$OUT" || die "cannot make the work folder"
log "work in $CE_DIR$([ "$CE_RESUMED" = yes ] && echo " (resumed)")"
log "finding shot changes..."
ce_scan || die "the scan failed"
ce_plan "$BLOCK_SECONDS" || die "could not plan the blocks"
N=$(ce_blocks)
FIRST=1 LAST=$N
if [ -n "$RANGE" ]; then
    FIRST=${RANGE%-*} LAST=${RANGE#*-}
    [[ $FIRST =~ ^[0-9]+$ && $LAST =~ ^[0-9]+$ && $FIRST -ge 1 && $LAST -le $N && $FIRST -le $LAST ]] ||
        die "--blocks wants FIRST-LAST within 1-$N"
fi
log "$N blocks; measuring $FIRST-$LAST"

# try_res I Q: measures the try unless cached; times in b<I>.q<Q>.t.
try_res() {
    local i=$1 q=$2 t0 t1 t2
    [ -s "$CE_DIR/b$i.q$q.res" ] && return 0
    t0=$(now)
    ce_encode "$i" "$q" || return 1
    t1=$(now)
    ce_try "$i" "$q" || return 1
    t2=$(now)
    rm -f -- "$CE_DIR/b$i.q$q.mkc"
    awk -v a="$t0" -v b="$t1" -v c="$t2" 'BEGIN { printf "%.1f %.1f\n", b - a, c - b }' >"$CE_DIR/b$i.q$q.t"
    log "      CQ $q: $(res_field "$i" "$q" 1), ratio $(ratio "$i" "$q") ($(cat "$CE_DIR/b$i.q$q.t") s)"
}

RESULTS="$OUT/results.tsv"
: >"$RESULTS"
declare -A PREV=()
for s in "${STRATEGIES[@]}"; do PREV[$s]=$Q_START; done
for ((i = FIRST - 1; i < LAST; i++)); do
    ce_block "$i"
    log "block $((i + 1))/$N: $CE_T0 s +$CE_SECS s"
    if [ ! -s "$CE_DIR/b$i.self.t" ]; then
        t0=$(now)
        ce_self "$i" || die "could not score the original"
        awk -v a="$t0" -v b="$(now)" 'BEGIN { printf "%.1f\n", b - a }' >"$CE_DIR/b$i.self.t"
    fi
    printf '%d\tself\t%s\n' "$((i + 1))" "$(cat "$CE_DIR/b$i.self.t")" >>"$RESULTS"
    for s in "${STRATEGIES[@]}"; do
        "s_$s" "$i" "${PREV[$s]}"
        bytes=0
        [ "$CHOSEN" = none ] || bytes=$(res_field "$i" "$CHOSEN" 6)
        printf '%d\t%s\t%d\t%s\t%s\t%s\n' "$((i + 1))" "$s" "${#TRIED[@]}" "$CHOSEN" "$bytes" "${TRIED[*]}" >>"$RESULTS"
        log "    $s: CQ $CHOSEN in ${#TRIED[@]} tries (${TRIED[*]})"
        [ "$CHOSEN" = none ] || PREV[$s]=$CHOSEN
    done
    for f in "$CE_DIR/b$i".q*.t; do
        q=${f##*.q}; q=${q%.t}
        printf '%d\ttry\t%s\t%s\n' "$((i + 1))" "$q" "$(tr ' ' '\t' <"$f")" >>"$RESULTS"
    done
    if [ -n "$OVERLAP" ] && [ ! -s "$CE_DIR/b$i.overlap" ]; then
        # The block's first try (the current search's) encoded while the
        # original is scored against itself, as a pipelined search would.
        q=$(awk -F'\t' -v b="$((i + 1))" '$1 == b && $2 == "current" { split($6, c, " "); print c[1] }' "$RESULTS" | tail -n 1)
        enc_alone=$(cut -d' ' -f1 "$CE_DIR/b$i.q$q.t")
        self_alone=$(cat "$CE_DIR/b$i.self.t")
        mkdir -p -- "$TMPDIR/ov"
        t0=$(now)
        ( CE_DIR=$TMPDIR/ov; ce_encode "$i" "$q" ) &
        ce_score "" "$TMPDIR/ov-self.json" || die "overlap: scoring failed"
        wait $! || die "overlap: encoding failed"
        together=$(awk -v a="$t0" -v b="$(now)" 'BEGIN { printf "%.1f\n", b - a }')
        rm -rf -- "$TMPDIR/ov" "$TMPDIR/ov-self.json"
        printf '%s %s %s\n' "$enc_alone" "$self_alone" "$together" >"$CE_DIR/b$i.overlap"
        log "    overlap: encode $enc_alone s + self $self_alone s apart, $together s together"
    fi
    [ ! -s "$CE_DIR/b$i.overlap" ] ||
        printf '%d\toverlap\t%s\n' "$((i + 1))" "$(tr ' ' '\t' <"$CE_DIR/b$i.overlap")" >>"$RESULTS"
done
log "results in $RESULTS"
