#!/usr/bin/env bash
#
# bd-encode.sh - shrinks a video just enough to fill a Blu-ray disc, as 10-bit
# HEVC, with the encoder the user picks from how long each would take. The
# encode is written to the hard drive; nothing is burned and no
# disc is needed. Linux (Fedora/GNOME) only.
#
#   1. Asks the disc size: 25, 50 or 100 GB (or --disc). With --disc drive the
#      free space of the disc in the optical drive is read instead (via
#      bd-burn.sh), and the times shown also cover burning and verifying it:
#      that is how bd-overnight.sh, which burns right after, runs this.
#   2. The number of discs is chosen: one fewer than the video takes as it is
#      (so a 2-disc video goes onto 1, a 4-disc one onto 3), or --discs. More
#      than one disc means the encode is then split into zip volumes, one per
#      disc, with bd-split.sh; every disc is taken to be the same size.
#      A video that already fits on that many discs is left alone (exit 3).
#      An HDR one that does not fit is refused: the blocks would be measured as
#      if they were SDR, and the HDR metadata could be lost.
#   3. The HEVC bitrate that fills those discs is worked out from the duration
#      and the size of the audio/subtitles, which are copied as they are. How
#      much fits, zip headers included, is bd-split.sh's answer (--payload).
#   4. Each encoder is timed on a short clip of the film and the user picks one
#      (or --preset), with the picture NVENC by blocks would give at this size,
#      guessed from short samples of the film. Least destructive first: x265 slow, NVENC by blocks,
#      plain NVENC (the GPU); without a working NVENC, x265 slow or medium.
#      NVENC by blocks cuts the film at shot changes into ~1-minute blocks,
#      measures each one (VMAF against the original) at a few quality levels,
#      and gives each block the level that brings its worst 2-second stretch to
#      one common loss, the lowest the disc allows. Plain NVENC at the same
#      size starves the hardest scenes (measured: a 2-second stretch losing 24
#      VMAF points, against under 5 by blocks). x265 slow needs none of this:
#      its second pass spreads the bits by need, and it measured better still.
#   5. The encode goes to ~/Videos/temp/NAME.bd.mkv, and its path is printed on
#      stdout (everything else goes to stderr), ready for bd-burn.sh. An encode
#      left there by an earlier run is checked and reused instead.
#
# Usage: bd-encode.sh [options] VIDEO     (see --help)

set -euo pipefail
# Decimal points, whatever the desktop locale (printf %f rejects "2.5" in pt_BR).
export LC_NUMERIC=C

SCRIPT_DIR=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")
BD_BURN="$SCRIPT_DIR/bd-burn.sh"
BD_SPLIT="$SCRIPT_DIR/bd-split.sh"

# shellcheck source=lib/disc-size.sh
source "$SCRIPT_DIR/lib/disc-size.sh"
# shellcheck source=lib/hdr.sh
source "$SCRIPT_DIR/lib/hdr.sh"
# shellcheck source=lib/night.sh
source "$SCRIPT_DIR/lib/night.sh"

DISC=""                # 25 | 50 | 100 | drive, empty: ask
DEVICE=""
DISCS=""
FORCE_PRESET=""
OUTPUT=""
ESTIMATE_ONLY=no
CHOOSE_ONLY=no         # --choose: bd-overnight.sh asks before it moves anything
NIGHT=no               # --night: the machine's power-saver profile while it runs

# Least destructive first. x265 beyond slow takes days on a 4K film for no
# visible gain at the light compression a disc needs, so it is not offered.
AUTO_OPTIONS=(slow blocks nvenc)
# Used when the GPU encoder is missing: the fastest sensible x265.
NO_NVENC_FALLBACK=medium
X265_PRESETS=(ultrafast superfast veryfast faster fast medium slow slower veryslow placebo)
# The clip each option is timed on, and how long any one option may be timed.
PROBE_CLIP_SECONDS=6
PROBE_MAX_SECONDS=90
# Timing a short clip is a rough guide; pad the projection.
PROJECTION_PAD=1.10

# NVENC by blocks: block length (the same as mkv-shrink.sh), the CQ levels
# every block is measured at, the range the fit may move in, and how many
# frames VMAF looks at (1 in N).
BLOCK_SECONDS=60
BLOCK_GRID=(15 21 27)
BLOCK_Q_MIN=8
BLOCK_Q_MAX=40
MEASURE_EVERY=3
# -maxrate lifts NVENC's own cap (near 10 Mb/s) on constant-quality encodes.
BLOCK_NVENC_OPTS=(-preset p7 -tune hq -rc vbr -multipass fullres -spatial-aq 1
    -profile:v main10 -pix_fmt p010le -maxrate 150M -bufsize 300M)

SIZE_SAFETY_PERMILLE=20              # muxing overhead and rate-control error
BURN_BYTES_PER_SEC=$((18 * 1000 * 1000))  # BD 4x; writing and reading back
BURN_FIXED_SECONDS=600               # spin-up, lead-in, closing the session
SPLIT_BYTES_PER_SEC=$((150 * 1000 * 1000))  # bd-split: writing, then testing
# The plan lists at most this many disc counts below what the video takes.
PLAN_ROWS=6
MIN_VIDEO_KBPS=300
ALREADY_FITS=3

log() { printf '[bd-encode %s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

human() { awk -v b="$1" 'BEGIN { printf "%.2f GiB", b / 1073741824 }'; }
hms() { printf '%dh%02dm' $(($1 / 3600)) $(($1 % 3600 / 60)); }
now() { date +%s; }

usage() {
    cat <<HELP
Usage: ${0##*/} [options] VIDEO

Shrinks VIDEO just enough to fill a Blu-ray disc, as 10-bit HEVC, writes it to
the hard drive and prints its path. Asks the disc size (25, 50 or 100 GB); no
disc is needed and nothing is burned. Audio and subtitles are copied as they
are. Each encoder is timed on a short clip, and you pick one from how long it
would take, from the best picture to the fastest: x265 slow, NVENC by blocks
(each ~1-minute block measured against the original, so the hardest scenes
keep the bits they need), plain NVENC. Short samples of the film tell, before
you pick, how much picture NVENC by blocks would lose at this size.

NVENC by blocks keeps its work in ~/Videos/temp/.NAME.chunks/, so an
interrupted run picks up at the block it was on.

A video that takes several discs as it is is shrunk to fill one disc fewer;
split the encode with bd-split.sh afterwards, one volume per disc. Every disc
is taken to be blank and of the same size.

HDR videos (HDR10, HDR10+, HLG, Dolby Vision) are refused: this script encodes
and measures SDR only.

Options:
  --disc SIZE    the disc to fill: 25, 50 or 100 (GB); skips the question.
                 "drive" reads the free space of the disc in the drive
                 instead, and the times shown then cover burning it too
  --device DEV   the drive to read, implies --disc drive (default: /dev/sr0,
                 else the first /dev/sr*); stdio:/path/file.iso uses an image
                 file instead (testing)
  --discs N      fill N discs (default: one fewer than VIDEO takes as it is)
  --preset NAME  skip the timing and the question: an x265 preset (slow, medium, ...), blocks
                 (NVENC by blocks) or nvenc (plain NVENC)
  --output FILE  where the encode goes (default ~/Videos/temp/NAME.bd.mkv)
  --night        quiet: hold the system's power-saver profile (no turbo, low
                 clock) while this runs; the previous one comes back at the
                 end. CPU work takes ~3x longer; the times shown count it
  --estimate     show how long each encoder would take, then stop
  --choose       ask which encoder, print its --preset name on stdout, then
                 stop (nothing is printed when an earlier encode would be
                 reused)
  -h, --help     this text

Exit status: 0 encoded (path on stdout); 3 VIDEO already fits on the discs as
it is, so nothing was done; 1 any other error.
HELP
}

# ------------------------------------------------------------------- probe

videos_dir() {
    local dir
    dir=$(xdg-user-dir VIDEOS 2>/dev/null) || dir=""
    [[ -n $dir && $dir != "$HOME" ]] || dir="$HOME/Videos"
    printf '%s\n' "$dir"
}

probe() {
    ffprobe -v error "$@" -of default=nw=1:nk=1 -- "$VIDEO"
}

# Stops when VIDEO is HDR, of any kind.
refuse_hdr() {
    local vjson frames kind
    vjson=$(ffprobe -v error -select_streams V:0 -show_streams -of json -- "$VIDEO" |
        jq -ce '.streams[0]') || die "Cannot read the video stream of $VIDEO."
    # Only tells HDR10+ from HDR10; the stream alone shows it is HDR.
    frames=$(hdr_probe_frames "$VIDEO" 2>/dev/null) || frames='{}'
    kind=$(hdr_kind "$vjson" "$frames") || die "Cannot tell whether $VIDEO is HDR."
    case $kind in
        sdr) return 0 ;;
        hdr10) kind=HDR10 ;;
        hdr10plus) kind=HDR10+ ;;
        hlg) kind=HLG ;;
        dolbyvision) kind="Dolby Vision" ;;
    esac
    die "${VIDEO##*/} is HDR ($kind); this script encodes SDR only. Nothing was encoded."
}

duration_of() { ffprobe -v error -show_entries format=duration -of csv=p=0 -- "$1"; }

# Bytes of the audio and subtitle streams, which are copied untouched.
copied_stream_bytes() {
    local stats audio subs
    if [[ -z $(probe -select_streams a -show_entries stream=index) &&
        -z $(probe -select_streams s -show_entries stream=index) ]]; then
        echo 0
        return
    fi
    stats=$(ffmpeg -nostdin -hide_banner -i "$VIDEO" -map '0:a?' -map '0:s?' \
        -c copy -f null - 2>&1 | grep -E 'audio:' | tail -1) ||
        die "Cannot measure the audio and subtitle streams."
    audio=$(grep -oP 'audio:\s*\K[0-9.]+' <<< "$stats")
    subs=$(grep -oP 'subtitle:\s*\K[0-9.]+' <<< "$stats")
    # ffmpeg reports KiB (spelled kB before version 7).
    awk -v a="$audio" -v s="$subs" 'BEGIN { printf "%d", (a + s) * 1024 }'
}

# True when FILE lasts as long as the source, give or take two seconds, and
# (with "full") reads through to the end: Matroska keeps the duration in its
# header, so a cut-off file still reports the full length. The read copies the
# streams without decoding, about a minute for a full disc. Only input-side
# errors count; the null output warns about harmless timestamps.
encode_complete() {
    local got errors
    got=$(duration_of "$1" 2>/dev/null) || return 1
    awk -v a="$got" -v b="$DURATION" 'BEGIN { d = a - b; exit !(a > 0 && d < 2 && d > -2) }' ||
        return 1
    [[ ${2:-} == full ]] || return 0
    errors=$(ffmpeg -nostdin -hide_banner -v error -i "$1" -map 0 -c copy -f null - 2>&1) ||
        return 1
    ! grep -q '^\[in#' <<< "$errors"
}

# --------------------------------------------------------------- encoders

# The ffmpeg video-encoder arguments for OPTION (an x265 preset or nvenc;
# blocks is timed as nvenc).
encoder_args() {
    if [[ $1 == nvenc || $1 == blocks ]]; then
        printf '%s\n' -c:v hevc_nvenc -preset p7 -tune hq -rc vbr -multipass fullres \
            -b:v "${VIDEO_KBPS}k" -profile:v main10 -pix_fmt p010le
    else
        printf '%s\n' -c:v libx265 -preset "$1" -b:v "${VIDEO_KBPS}k" -pix_fmt yuv420p10le
    fi
}

# x265 runs twice over the film; NVENC does its passes within a single run.
encoder_runs() { [[ $1 == nvenc ]] && echo 1 || echo 2; }

option_title() {
    case $1 in
        nvenc) echo "NVENC p7 (GPU)" ;;
        blocks) echo "NVENC p7 by blocks (GPU, measured scene by scene)" ;;
        *) echo "x265 $1" ;;
    esac
}

has_vmaf() {
    local filters
    filters=$(ffmpeg -hide_banner -filters 2>/dev/null) || return 1
    [[ $filters == *" libvmaf "* ]]
}

# True when the GPU encoder is present and actually works here.
nvenc_works() {
    local caps
    caps=$(ffmpeg -hide_banner -encoders 2>/dev/null) || return 1
    grep -q ' hevc_nvenc ' <<< "$caps" || return 1
    ffmpeg -nostdin -v error -f lavfi -i color=black:s=256x256:d=0.2 \
        -c:v hevc_nvenc -profile:v main10 -pix_fmt p010le -f null - 2>/dev/null
}

# Encodes VIDEO into OUTPUT with OPTION, keeping every other stream.
encode() {
    local option=$1 output=$2 part="$2.part.mkv" i codec stats="$WORK/full.stats"
    local -a enc extra=(-map '0:a?' -map '0:s?' -map '0:t?' -map_chapters 0
        -map_metadata 0 -c copy)
    local -a ff=(ffmpeg -nostdin -hide_banner -loglevel error -stats -stats_period 60 -y)
    mapfile -t enc < <(encoder_args "$option")
    # MP4 text subtitles cannot go into Matroska as they are.
    i=0
    while IFS= read -r codec; do
        [[ $codec != mov_text ]] || extra+=("-c:s:$i" srt)
        i=$((i + 1))
    done < <(probe -select_streams s -show_entries stream=codec_name)
    log "Encoding with $(option_title "$option") at ${VIDEO_KBPS} kb/s..."
    # ffmpeg's progress goes to stderr; stdout carries only the final path.
    if [[ $option == nvenc ]]; then
        "${ff[@]}" -i "$VIDEO" -map 0:V:0 "${extra[@]}" "${enc[@]}" "$part" >&2 ||
            { rm -f -- "$part"; die "Encoding failed."; }
    else
        log "Pass 1 of 2..."
        "${ff[@]}" -i "$VIDEO" -map 0:V:0 "${enc[@]}" \
            -x265-params "pass=1:stats=$stats:log-level=error" -an -sn -dn -f null - >&2 ||
            die "Encoding failed in pass 1."
        log "Pass 2 of 2..."
        "${ff[@]}" -i "$VIDEO" -map 0:V:0 "${extra[@]}" "${enc[@]}" \
            -x265-params "pass=2:stats=$stats:log-level=error" "$part" >&2 ||
            { rm -f -- "$part"; die "Encoding failed in pass 2."; }
    fi
    mv -- "$part" "$output"
    encode_complete "$output" ||
        die "The encode lasts $(duration_of "$output")s, the source ${DURATION}s. Kept for inspection: $output"
    log "Encoded: $output ($(human "$(stat -c %s -- "$output")"))."
}

# ----------------------------------------------------------- NVENC by blocks

# What lib/chunk-encode.sh asks of its caller.
quiet() {
    "$@" 2>"$WORK/cmd.log" && return 0
    tail -n 5 "$WORK/cmd.log" | sed 's/^/        /' >&2
    return 1
}
ce_quality_args() { printf '%s\n' -cq "$1" -b:v 0; }

# Writes the model: for every block and every CQ in the fit's range, the
# predicted worst-2-second loss and bytes ("block cq stretch bytes"), from the
# grid's measurements ("block cq stretch bytes" per line in GRID_FILE):
# straight lines between the measured levels (bytes on a log scale), carried
# on past the ends, and kept monotonic (a higher CQ never predicts a smaller
# loss or more bytes).
blocks_model() {
    awk -v qmin="$BLOCK_Q_MIN" -v qmax="$BLOCK_Q_MAX" '
        { i = $1; k = ++n[i]; gq[i, k] = $2; gs[i, k] = $3; gb[i, k] = log($4 > 1 ? $4 : 1)
          if (i + 1 > nb) nb = i + 1 }
        function at(arr, i, q,    m, k, lo) {
            m = n[i]
            if (m == 1) return arr[i, 1]
            lo = 1
            for (k = 1; k < m - 1; k++) if (q > gq[i, k + 1]) lo = k + 1
            return arr[i, lo] + (arr[i, lo + 1] - arr[i, lo]) * (q - gq[i, lo]) / (gq[i, lo + 1] - gq[i, lo])
        }
        END {
            for (i = 0; i < nb; i++) {
                ps = -1e9; pb = 1e18
                for (q = qmin; q <= qmax; q++) {
                    s = at(gs, i, q); b = exp(at(gb, i, q))
                    if (s < 0) s = 0
                    if (s < ps) s = ps
                    if (b > pb) b = pb
                    ps = s; pb = b
                    printf "%d %d %.4f %d\n", i, q, s, b
                }
            }
        }' "$1"
}

# Prints one CQ per block: the lowest common loss level whose predicted sizes
# add up to BUDGET, each block at the highest (cheapest) CQ within that level.
blocks_fit() {
    awk -v budget="$2" -v qmin="$BLOCK_Q_MIN" -v qmax="$BLOCK_Q_MAX" '
        { s[$1, $2] = $3; b[$1, $2] = $4; if ($1 + 1 > nb) nb = $1 + 1 }
        function pick(level,    i, q, total) {
            total = 0
            for (i = 0; i < nb; i++) {
                for (q = qmax; q > qmin && s[i, q] > level; q--);
                choice[i] = q; total += b[i, q]
            }
            return total
        }
        END {
            lo = 0; hi = 100
            if (pick(hi) > budget) lo = hi
            for (it = 0; it < 60 && lo < hi; it++) {
                mid = (lo + hi) / 2
                if (pick(mid) <= budget) hi = mid; else lo = mid
            }
            pick(hi)
            for (i = 0; i < nb; i++) print choice[i]
        }' "$1"
}

blocks_pred() { awk -v i="$2" -v q="$3" '$1 == i && $2 == q { print $3; exit }' "$1"; }

# Loads lib/chunk-encode.sh, set up for the blocks.
blocks_setup() {
    # shellcheck source=lib/chunk-encode.sh
    source "$SCRIPT_DIR/lib/chunk-encode.sh"
    CE_ENC_CODEC=hevc_nvenc CE_ENC_OPTS=("${BLOCK_NVENC_OPTS[@]}") CE_QNAME=CQ
    CE_MEASURE_EVERY=$MEASURE_EVERY THREADS=$(nproc)
    # The pass/fail limits are mkv-shrink's business; here only the numbers count.
    CE_MAX_LOSS=100 CE_MAX_STRETCH_LOSS=100 CE_CAMBI_MAX=100 CE_CAMBI_MARGIN=0
}

# sample_quality: what NVENC by blocks would lose at this size, guessed from
# short samples of the film: they are measured at the ends of the grid and
# fitted to their share of the budget, as encode_blocks does with the blocks.
# Prints "SAMPLES MEDIAN HIGHEST" (worst-2-second loss); fails when the film is
# too short or cannot be measured. Run it in a subshell: it sets CE_*.
sample_quality() {
    local n k q fps grid="$WORK/samples/grid" budget secs=0
    local -a fit
    blocks_setup
    n=$(ce_sample_plan "$DURATION")
    (( n > 0 )) || return 1
    fps=$(awk -v f="$FRAMES" -v d="$DURATION" 'BEGIN { printf "%.6f", f / d }')
    CE_SRC=$VIDEO CE_DIR="$WORK/samples"
    mkdir -p -- "$CE_DIR" && : > "$grid" || return 1
    for ((k = 0; k < n; k++)); do
        ce_sample "$k" "$n" "$DURATION" "$fps"
        for q in "${BLOCK_GRID[0]}" "${BLOCK_GRID[-1]}"; do
            ce_sample_try "$k" "$q" || return 1
            printf '%d %d %s %s\n' "$k" "$q" "$(ce_result "s$k" "$q" 3)" "$(ce_result "s$k" "$q" 6)" >> "$grid"
        done
        secs=$(awk -v a="$secs" -v b="$CE_SECS" 'BEGIN { print a + b }')
    done
    budget=$(awk -v b="$VIDEO_BUDGET" -v s="$secs" -v d="$DURATION" 'BEGIN { printf "%.0f", b * s / d }')
    blocks_model "$grid" > "$CE_DIR/model"
    mapfile -t fit < <(blocks_fit "$CE_DIR/model" "$budget")
    (( ${#fit[@]} == n )) || return 1
    for ((k = 0; k < n; k++)); do blocks_pred "$CE_DIR/model" "$k" "${fit[k]}"; done | sort -n |
        awk '{ v[NR] = $1 } END { printf "%d %.1f %.1f\n", NR, v[int((NR + 1) / 2)], v[NR] }'
}

# Encodes VIDEO into OUTPUT with NVENC by blocks, filling VIDEO_BUDGET bytes.
encode_blocks() {
    local output=$1 part="$1.part.mkv" n i q k total size new best bs s grid model key codec
    blocks_setup
    CE_JOIN_ARGS=()
    i=0
    while IFS= read -r codec; do
        [[ $codec != mov_text ]] || CE_JOIN_ARGS+=("-c:s:$i" srt)
        i=$((i + 1))
    done < <(probe -select_streams s -show_entries stream=codec_name)

    # The budget is not in the key: the measurements hold for any disc.
    key="bd-encode v1 ${CE_ENC_OPTS[*]} grid=${BLOCK_GRID[*]} every=$MEASURE_EVERY block=$BLOCK_SECONDS scdet=$CE_SCDET_THRESHOLD"
    ce_open "$VIDEO" "$key" "$TEMP_DIR" || die "Cannot make the work folder in $TEMP_DIR."
    [[ $CE_RESUMED == no ]] || log "Resuming the block work of an earlier run ($CE_DIR)."
    log "Looking for shot changes..."
    ce_scan || die "The shot scan failed."
    ce_plan "$BLOCK_SECONDS" || die "Could not plan the blocks."
    n=$(ce_blocks)
    log "$(ce_frame_count) frames, $(wc -l < "$CE_DIR/cuts") shot changes: $n blocks of ~${BLOCK_SECONDS}s."
    log "Measuring each block at CQ ${BLOCK_GRID[*]} (VMAF and banding on 1 frame in $MEASURE_EVERY)..."
    grid="$CE_DIR/grid"
    : > "$grid"
    for ((i = 0; i < n; i++)); do
        ce_block "$i"
        log "  block $((i + 1))/$n: $(awk -v t="$CE_T0" 'BEGIN { printf "%d:%02d", t / 60, t % 60 }') +$(printf '%.0f' "$CE_SECS")s"
        ce_self "$i" || die "Could not measure the original, block $((i + 1))."
        for q in "${BLOCK_GRID[@]}"; do
            if [[ ! -s $CE_DIR/b$i.q$q.res ]]; then
                ce_try "$i" "$q" || die "Encoding or measuring block $((i + 1)) at CQ $q failed."
                # Only the numbers are kept; the fit encodes again what it picks.
                rm -f -- "$CE_DIR/b$i.q$q.mkc"
            fi
            log "$(printf '    CQ %2d: loss %5.2f, worst 2s %5.2f, banding %4.1f, %6.1f Mb/s' "$q" \
                "$(ce_result "$i" "$q" 2)" "$(ce_result "$i" "$q" 3)" "$(ce_result "$i" "$q" 4)" \
                "$(awk -v b="$(ce_result "$i" "$q" 6)" -v s="$CE_SECS" 'BEGIN { print b * 8 / s / 1e6 }')")"
            printf '%d %d %s %s\n' "$i" "$q" "$(ce_result "$i" "$q" 3)" "$(ce_result "$i" "$q" 6)" >> "$grid"
        done
    done
    model="$CE_DIR/model"
    blocks_model "$grid" > "$model"

    local -a Q SZ
    mapfile -t Q < <(blocks_fit "$model" "$VIDEO_BUDGET")
    (( ${#Q[@]} == n )) || die "The fit gave ${#Q[@]} levels for $n blocks."
    log "Fitting $(human "$VIDEO_BUDGET") of video: CQ per block ${Q[*]}; encoding..."
    total=0
    for ((i = 0; i < n; i++)); do
        ce_block "$i"
        ce_encode "$i" "${Q[i]}" || die "Encoding block $((i + 1)) failed."
        SZ[i]=$(stat -c %s -- "$CE_DIR/b$i.q${Q[i]}.mkc")
        total=$((total + SZ[i]))
    done
    # Over the budget (the prediction is a guess): a step up in CQ on the block
    # predicted to suffer least from it, until it fits.
    while (( total > VIDEO_BUDGET )); do
        best=-1 bs=""
        for ((i = 0; i < n; i++)); do
            (( Q[i] < BLOCK_Q_MAX )) || continue
            s=$(blocks_pred "$model" "$i" $((Q[i] + 1)))
            if [[ -z $bs ]] || awk -v a="$s" -v b="$bs" 'BEGIN { exit !(a < b) }'; then best=$i bs=$s; fi
        done
        (( best >= 0 )) || die "Even CQ $BLOCK_Q_MAX everywhere does not fit $(human "$VIDEO_BUDGET")."
        ce_block "$best"
        ce_encode "$best" $((Q[best] + 1)) || die "Encoding block $((best + 1)) failed."
        rm -f -- "$CE_DIR/b$best.q${Q[best]}.mkc"
        Q[best]=$((Q[best] + 1))
        size=$(stat -c %s -- "$CE_DIR/b$best.q${Q[best]}.mkc")
        total=$((total - SZ[best] + size)) SZ[best]=$size
        log "  $(human "$total") is over; block $((best + 1)) to CQ ${Q[best]}"
    done
    # Room left over: a step down in CQ on the block predicted to lose most,
    # while it still fits.
    while :; do
        best=-1 bs=""
        for ((i = 0; i < n; i++)); do
            (( Q[i] > BLOCK_Q_MIN )) || continue
            s=$(blocks_pred "$model" "$i" "${Q[i]}")
            if [[ -z $bs ]] || awk -v a="$s" -v b="$bs" 'BEGIN { exit !(a > b) }'; then best=$i bs=$s; fi
        done
        (( best >= 0 )) || break
        ce_block "$best"
        ce_encode "$best" $((Q[best] - 1)) || die "Encoding block $((best + 1)) failed."
        new="$CE_DIR/b$best.q$((Q[best] - 1)).mkc"
        size=$(stat -c %s -- "$new")
        if (( total - SZ[best] + size > VIDEO_BUDGET )); then
            rm -f -- "$new"
            break
        fi
        rm -f -- "$CE_DIR/b$best.q${Q[best]}.mkc"
        Q[best]=$((Q[best] - 1))
        total=$((total - SZ[best] + size)) SZ[best]=$size
        log "  room left; block $((best + 1)) to CQ ${Q[best]} ($(human "$total"))"
    done
    for ((i = 0; i < n; i++)); do printf '%s\n' "${Q[i]}" > "$CE_DIR/b$i.done"; done
    log "Chosen CQ per block: ${Q[*]} ($(human "$total") of video). Joining..."

    ce_join "$part" || { rm -f -- "$part"; die "Joining the blocks failed."; }
    k=$(ffprobe -v error -count_packets -select_streams v:0 -show_entries stream=nb_read_packets -of json -- "$part" | jq -r ".streams[0].nb_read_packets")
    [[ $k == "$(ce_frame_count)" ]] ||
        die "The joined video has $k frames, the original $(ce_frame_count). Kept for inspection: $part"
    size=$(stat -c %s -- "$part")
    (( size <= PAYLOAD )) ||
        die "The joined encode ($(human "$size")) does not fit $(human "$PAYLOAD"). Kept for inspection: $part"
    mv -- "$part" "$output"
    encode_complete "$output" ||
        die "The encode lasts $(duration_of "$output")s, the source ${DURATION}s. Kept for inspection: $output"
    ce_close
    log "Encoded: $output ($(human "$size"))."
}

# ------------------------------------------------------------------ choice

# Prints the frames OPTION encodes per second, timed on a clip from the middle
# of the film read straight from the source (so decoding is counted too). The
# rate is taken between progress reports once frames are coming out, so start-up
# and x265's look-ahead delay do not count. Slow presets are stopped after
# PROBE_MAX_SECONDS; one that has output nothing by then fails.
probe_fps() {
    local option=$1 marks="$WORK/probe.marks" pos line start cache="$WORK/fps.$1"
    local -a enc
    # Timed once per run, however many options ask.
    [[ -s $cache ]] && { cat -- "$cache"; return 0; }
    mapfile -t enc < <(encoder_args "$option")
    [[ $option == nvenc ]] || enc+=(-x265-params log-level=error)
    pos=$(awk -v d="$DURATION" 'BEGIN { printf "%.3f", d / 2 }')
    : > "$marks"
    start=$(date +%s.%N)
    # -k: x265 would otherwise finish every frame in its look-ahead first.
    timeout -s INT -k 5 "$PROBE_MAX_SECONDS" ffmpeg -nostdin -v error -y -ss "$pos" \
        -i "$VIDEO" -t "$PROBE_CLIP_SECONDS" -map 0:V:0 "${enc[@]}" \
        -stats_period 1 -progress pipe:1 -f null - 2>/dev/null |
        while IFS= read -r line; do
            [[ $line == frame=* ]] || continue
            printf '%s %s\n' "$(date +%s.%N)" "${line#frame=}"
        done > "$marks" || true
    # A fast encoder can finish the whole clip between two reports; its overall
    # rate is then the measure (start-up included, so on the safe side).
    awk -v s="$start" '$2 > 0 { if (!n++) { t0 = $1; f0 = $2 } t1 = $1; f1 = $2 }
        END {
            if (n >= 2 && f1 > f0 && t1 > t0) printf "%.4f", (f1 - f0) / (t1 - t0)
            else if (n >= 1 && t1 > s) printf "%.4f", f1 / (t1 - s)
            else exit 1
        }' "$marks" > "$cache" || { rm -f -- "$cache"; return 1; }
    cat -- "$cache"
}

# Prints the frames per second VMAF (with banding) compares, measuring one
# frame in MEASURE_EVERY, timed on the clip probe_fps uses against itself.
probe_vmaf_fps() {
    local pos start end model=""
    pos=$(awk -v d="$DURATION" 'BEGIN { printf "%.3f", d / 2 }')
    (( VHEIGHT <= 1440 )) || model="model='version=vmaf_4k_v0.6.1':"
    start=$(date +%s.%N)
    timeout -s INT -k 5 "$PROBE_MAX_SECONDS" ffmpeg -nostdin -v error \
        -ss "$pos" -t "$PROBE_CLIP_SECONDS" -i "$VIDEO" -ss "$pos" -t "$PROBE_CLIP_SECONDS" -i "$VIDEO" \
        -lavfi "[0:V:0]format=yuv420p[d];[1:V:0]format=yuv420p[r];[d][r]libvmaf=${model}n_threads=$(nproc):n_subsample=$MEASURE_EVERY:feature=name=cambi" \
        -f null - 2>/dev/null || return 1
    end=$(date +%s.%N)
    awk -v f="$FRAMES" -v d="$DURATION" -v c="$PROBE_CLIP_SECONDS" -v a="$start" -v b="$end" \
        'BEGIN { printf "%.4f", f / d * c / (b - a) }'
}

# Prints the projected seconds to encode the whole film with OPTION; fails when
# it cannot be timed.
projected_seconds() {
    local option=$1 fps vfps
    fps=$(probe_fps "$option") || return 1
    if [[ $option == blocks ]]; then
        vfps=$(probe_vmaf_fps) || return 1
        log "  $(option_title "$option"): encodes $(printf '%.2f' "$fps") fps, measures $(printf '%.2f' "$vfps") fps"
        # Each grid level is encoded and measured, the original is measured
        # against itself, the shot scan reads it once more, and the fit encodes
        # every block once or twice.
        awk -v f="$FRAMES" -v g="${#BLOCK_GRID[@]}" -v e="$fps" -v v="$vfps" -v p="$PROJECTION_PAD" \
            'BEGIN { printf "%d", f * ((g + 1.5) / e + (g + 1.5) / v) * p }'
        return
    fi
    log "  $(option_title "$option"): $(printf '%.2f' "$fps") fps"
    awk -v f="$FRAMES" -v r="$(encoder_runs "$option")" -v s="$fps" -v p="$PROJECTION_PAD" \
        'BEGIN { printf "%d", f * r / s * p }'
}

# Times every option and shows how long each would take, least destructive
# first. Sets OPTIONS to those that work.
show_options() {
    local option secs i t0 when title burn_note='' quality='' got mid top
    local -a times=() offered=()
    OPTIONS=("${AUTO_OPTIONS[@]}")
    if ! nvenc_works; then
        log "No working NVENC here; x265 $NO_NVENC_FALLBACK takes its place."
        OPTIONS=(slow "$NO_NVENC_FALLBACK")
    elif ! has_vmaf; then
        log "NVENC by blocks needs libvmaf in ffmpeg; it is left out."
        OPTIONS=(slow nvenc)
    fi
    log "Timing ${#OPTIONS[@]} encoders on a ${PROBE_CLIP_SECONDS}s clip; this can take a few minutes..."
    for option in "${OPTIONS[@]}"; do
        t0=$(now)
        if ! secs=$(projected_seconds "$option"); then
            # Failing early is an error; running out of time is only slowness,
            # and the user may still want it.
            if (( $(now) - t0 < PROBE_MAX_SECONDS - 1 )); then
                log "  $(option_title "$option"): does not work on this video; left out."
                continue
            fi
            secs=''
        fi
        offered+=("$option") times+=("$secs")
        # The picture to expect, for the choice below.
        if [[ $option == blocks ]]; then
            log "  trying samples of the film at this size..."
            if quality=$(sample_quality); then
                read -r got mid top <<< "$quality"
                quality="by $got samples, the worst 2 s of a scene lose ~$mid VMAF points, ~$top in the hardest (from ~6 it starts to show)"
            else
                quality=''
            fi
        fi
    done
    (( ${#offered[@]} > 0 )) || die "No encoder works on this video."
    OPTIONS=("${offered[@]}")
    (( BURN_SECONDS == 0 )) || burn_note=", burned and verified (~$(hms "$BURN_SECONDS"))"
    echo "Encoders, from the best picture to the fastest:" >&2
    for i in "${!OPTIONS[@]}"; do
        title=$(option_title "${OPTIONS[i]}")
        if [[ -n ${times[i]} ]]; then
            when=$(date -d "@$(( $(now) + times[i] + BURN_SECONDS ))" '+%a %d/%m %H:%M')
            echo "  $((i + 1))) $title: ~$(hms "${times[i]}"), done$burn_note ~$when" >&2
        else
            echo "  $((i + 1))) $title: too slow to time (over ${PROBE_MAX_SECONDS}s for a ${PROBE_CLIP_SECONDS}s clip)" >&2
        fi
        [[ ${OPTIONS[i]} != blocks || -z $quality ]] || echo "     $quality" >&2
    done
}

# Asks which of OPTIONS to use, on stderr, and sets PRESET.
choose_preset() {
    local reply
    while :; do
        read -r -p "Choice [1-${#OPTIONS[@]}]: " reply ||
            die "No encoder was chosen; --preset picks one without asking."
        if [[ $reply =~ ^[1-9]$ ]] && (( reply <= ${#OPTIONS[@]} )); then
            PRESET=${OPTIONS[reply - 1]}
            log "Chosen: $(option_title "$PRESET")."
            return
        fi
        echo "Please type a number from 1 to ${#OPTIONS[@]}." >&2
    done
}

# -------------------------------------------------------------------- plan

# The encode size that fills N discs, with the safety margin.
target_for() {
    local payload
    payload=$("$BD_SPLIT" "${SPLIT_ARGS[@]}" --payload "$1") ||
        die "Cannot work out how much fits on $1 disc(s)."
    awk -v p="$payload" -v s="$SIZE_SAFETY_PERMILLE" 'BEGIN { printf "%d", p * (1 - s / 1000) }'
}

kbps_for() {
    awk -v t="$1" -v c="$2" -v d="$DURATION" 'BEGIN { printf "%d", (t - c) * 8 / d / 1000 }'
}

# Shows what each disc count below NEEDED would give, and the chosen one disc
# by disc. Sets VOLUME, the bytes one disc holds.
show_plan() {
    local needed=$1 copied=$2 target=$3 n t kbps mark last i
    local -a sizes=()
    VOLUME=$("$BD_SPLIT" "${SPLIT_ARGS[@]}" --payload 1) || die "Cannot read the disc size."
    log "${VIDEO##*/} is $(human "$(stat -c %s -- "$VIDEO")"), $(human "$copied") of it audio/subtitles (copied as-is): $needed discs as it is."
    for ((n = needed - 1; n >= 1 && n >= needed - PLAN_ROWS; n--)); do
        if (( n == DISCS )); then t=$target; else t=$(target_for "$n"); fi
        kbps=$(kbps_for "$t" "$copied")
        mark=''
        (( n != DISCS )) || mark='  <- chosen'
        (( kbps >= MIN_VIDEO_KBPS )) || mark="$mark  (too little for the picture)"
        log "$(printf '  %2d disc%s: ~%s, video %6.1f Mb/s%s' "$n" "$( ((n > 1)) && echo s || echo ' ')" \
            "$(human "$t")" "$(awk -v k="$kbps" 'BEGIN { print k / 1000 }')" "$mark")"
    done
    if (( DISCS == 1 )); then
        log "Plan: ~$(human "$target") on 1 disc, video ${VIDEO_KBPS} kb/s."
        return 0
    fi
    for ((i = 1; i < DISCS; i++)); do sizes+=("$(human "$VOLUME")"); done
    last=$((target - (DISCS - 1) * VOLUME))
    sizes+=("$(human "$last")")
    local joined
    joined=$(IFS='+'; echo "${sizes[*]}")
    log "Plan: ~$(human "$target") on $DISCS discs (${joined//+/ + }), video ${VIDEO_KBPS} kb/s; split with bd-split.sh."
}

# Sets SPLIT_ARGS, what tells bd-split.sh how much one disc holds: the size
# asked for, or the disc in the drive.
choose_disc() {
    local free
    if [[ $DISC == drive ]]; then
        SPLIT_ARGS=()
        [[ -z $DEVICE ]] || SPLIT_ARGS=(--device "$DEVICE")
        free=$("$BD_BURN" --free "${SPLIT_ARGS[@]}") || die "No writable disc in the drive."
        log "Disc free space: $(human "$free")."
        return 0
    fi
    if [[ -n $DISC ]]; then set_capacity "$DISC"; else choose_capacity; fi
    SPLIT_ARGS=(--size "$USABLE")
    log "Disc: $CAP_NAME, $(human "$USABLE") usable."
}

# ------------------------------------------------------------------- main

parse_args() {
    VIDEO=""
    while [[ $# -gt 0 ]]; do
        case $1 in
            -h|--help) usage; exit 0 ;;
            --disc|--device|--discs|--preset|--output)
                [[ $# -ge 2 && -n $2 ]] || die "Missing value for $1."
                case $1 in
                    --disc) DISC=$2 ;; --device) DEVICE=$2 ;; --discs) DISCS=$2 ;;
                    --preset) FORCE_PRESET=$2 ;; --output) OUTPUT=$2 ;;
                esac
                shift 2 ;;
            --estimate) ESTIMATE_ONLY=yes; shift ;;
            --choose) CHOOSE_ONLY=yes; shift ;;
            --night) NIGHT=yes; shift ;;
            -*) die "Unknown option: $1 (see --help)." ;;
            *) [[ -z $VIDEO ]] || die "Give one video only."; VIDEO=$1; shift ;;
        esac
    done
    [[ -n $VIDEO ]] || { usage >&2; exit 1; }
    [[ -f $VIDEO ]] || die "Not a file: $VIDEO"
    VIDEO=$(realpath -- "$VIDEO")
    [[ -z $DEVICE || -n $DISC ]] || DISC=drive
    case $DISC in
        ''|25|50|100|drive) ;;
        *) die "--disc wants 25, 50, 100 or drive." ;;
    esac
    [[ -z $DEVICE || $DISC == drive ]] || die "--device goes with --disc drive, not --disc $DISC."
    [[ -z $DISCS || $DISCS =~ ^[1-9][0-9]*$ ]] || die "--discs wants a number of discs, e.g. 3"
    if [[ -n $FORCE_PRESET && $FORCE_PRESET != nvenc && $FORCE_PRESET != blocks &&
        " ${X265_PRESETS[*]} " != *" $FORCE_PRESET "* ]]; then
        die "Unknown preset: $FORCE_PRESET (an x265 preset, blocks or nvenc)."
    fi
}

preflight() {
    local bin caps
    for bin in ffmpeg ffprobe awk timeout jq; do
        command -v "$bin" >/dev/null || die "Missing command: $bin"
    done
    [[ $DISC != drive || -x $BD_BURN ]] || die "bd-burn.sh is missing next to this script: $BD_BURN"
    [[ -x $BD_SPLIT ]] || die "bd-split.sh is missing next to this script: $BD_SPLIT"
    # Captured first: grep -q quitting early would SIGPIPE ffmpeg under pipefail.
    caps=$(ffmpeg -hide_banner -encoders 2>/dev/null) || caps=''
    grep -q ' libx265 ' <<< "$caps" ||
        die "This ffmpeg has no libx265 (install ffmpeg from RPM Fusion)."
    if [[ $FORCE_PRESET == nvenc || $FORCE_PRESET == blocks ]]; then
        nvenc_works || die "NVENC was asked for, but it does not work here."
    fi
    if [[ $FORCE_PRESET == blocks ]]; then
        has_vmaf || die "NVENC by blocks needs an ffmpeg with libvmaf."
    fi
}

main() {
    parse_args "$@"
    # An encode runs for hours; GNOME would suspend an idle machine meanwhile.
    if [[ -z ${BD_INHIBITED:-} && $ESTIMATE_ONLY == no ]] &&
        command -v systemd-inhibit >/dev/null; then
        BD_INHIBITED=1 exec systemd-inhibit --what=sleep:idle --who=bd-encode \
            --why="Encoding a video for a disc" bash "${BASH_SOURCE[0]}" "$@"
    fi
    preflight
    choose_disc

    [[ $(probe -select_streams V:0 -show_entries stream=codec_type) == video ]] ||
        die "No video stream in $VIDEO."
    local name=${VIDEO##*/} stem needed payload
    stem=${name%.*}
    needed=$("$BD_SPLIT" "${SPLIT_ARGS[@]}" --discs-needed "$VIDEO") ||
        die "Cannot work out how many discs $name takes."
    if [[ -z $DISCS ]]; then
        DISCS=$((needed > 1 ? needed - 1 : 1))
    fi
    if (( needed <= DISCS )); then
        if (( needed == 1 )); then
            log "$name ($(human "$(stat -c %s -- "$VIDEO")")) already fits on the disc. Nothing to do."
        else
            log "$name ($(human "$(stat -c %s -- "$VIDEO")")) already fits on $needed discs; split it as it is with bd-split.sh. Nothing to do."
        fi
        exit "$ALREADY_FITS"
    fi
    refuse_hdr
    payload=$("$BD_SPLIT" "${SPLIT_ARGS[@]}" --payload "$DISCS") ||
        die "Cannot work out how much fits on $DISCS discs."

    DURATION=$(duration_of "$VIDEO")
    [[ $DURATION =~ ^[0-9.]+$ ]] || die "Cannot read the duration of $name."
    local temp_dir
    temp_dir="$(videos_dir)/temp"
    TEMP_DIR=$temp_dir
    [[ -n $OUTPUT ]] || OUTPUT="$temp_dir/$stem.bd.mkv"
    mkdir -p -- "$temp_dir" "$(dirname -- "$OUTPUT")"

    if [[ -e $OUTPUT ]]; then
        [[ $CHOOSE_ONLY == no ]] || exit 0
        # Left by an earlier run whose burn failed. encode() names it only
        # once ffmpeg has succeeded; it is read through again anyway.
        log "Found an encode from an earlier run; checking it reads through to the end..."
        encode_complete "$OUTPUT" full ||
            die "$OUTPUT is left from an earlier run but is not a complete encode of $name; remove it to encode again."
        (( $(stat -c %s -- "$OUTPUT") <= payload )) ||
            die "$OUTPUT is left from an earlier run but does not fit on $DISCS disc(s); it was made for more. Remove it to encode again, or pass --discs."
        log "Reusing the encode from an earlier run: $OUTPUT ($(human "$(stat -c %s -- "$OUTPUT")")); not encoding again."
        [[ $ESTIMATE_ONLY == yes ]] || printf '%s\n' "$OUTPUT"
        exit 0
    fi

    FRAMES=$(probe -select_streams V:0 -show_entries stream=avg_frame_rate |
        awk -F/ -v d="$DURATION" '{ printf "%d", d * ($2 > 0 ? $1 / $2 : $1) }')
    local copied target
    copied=$(copied_stream_bytes)
    target=$(awk -v p="$payload" -v s="$SIZE_SAFETY_PERMILLE" \
        'BEGIN { printf "%d", p * (1 - s / 1000) }')
    VIDEO_BUDGET=$((target - copied)) PAYLOAD=$payload
    VHEIGHT=$(probe -select_streams V:0 -show_entries stream=height)
    VIDEO_KBPS=$(awk -v t="$target" -v c="$copied" -v d="$DURATION" \
        'BEGIN { printf "%d", (t - c) * 8 / d / 1000 }')
    show_plan "$needed" "$copied" "$target"
    (( VIDEO_KBPS >= MIN_VIDEO_KBPS )) ||
        die "That leaves only ${VIDEO_KBPS} kb/s for the picture; too little to be worth it."
    # A burn follows only when the disc is in the drive. Only the first disc
    # burns unattended; the rest wait for someone to swap discs, so the times
    # count the split and that one disc.
    if [[ $DISC != drive ]]; then
        BURN_SECONDS=0
    elif (( DISCS == 1 )); then
        BURN_SECONDS=$((2 * target / BURN_BYTES_PER_SEC + BURN_FIXED_SECONDS))
    else
        BURN_SECONDS=$((target / SPLIT_BYTES_PER_SEC +
            2 * VOLUME / BURN_BYTES_PER_SEC + BURN_FIXED_SECONDS))
    fi

    # x265 stats and timing scratch go on the same disk as the videos.
    WORK=$(mktemp -d "$temp_dir/.bd-encode.XXXXXX")
    trap 'rm -rf -- "$WORK"' EXIT

    # Before the encoders are timed: they must be timed at the speed they get.
    [[ $NIGHT == no ]] || night_hold bd-encode || exit 1

    if [[ -n $FORCE_PRESET && $ESTIMATE_ONLY == no ]]; then
        PRESET=$FORCE_PRESET
        log "Using $(option_title "$PRESET") as asked."
    else
        show_options
        if [[ $ESTIMATE_ONLY == yes ]]; then
            log "Estimate only; nothing was encoded."
            exit 0
        fi
        choose_preset
    fi
    if [[ $CHOOSE_ONLY == yes ]]; then
        printf '%s\n' "$PRESET"
        exit 0
    fi
    if [[ $PRESET == blocks ]]; then
        encode_blocks "$OUTPUT"
    else
        encode "$PRESET" "$OUTPUT"
    fi
    (( DISCS == 1 )) ||
        log "Fills $DISCS discs once split: bd-split.sh ${SPLIT_ARGS[*]} '$OUTPUT', then bd-burn.sh --each on the volumes."
    printf '%s\n' "$OUTPUT"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
