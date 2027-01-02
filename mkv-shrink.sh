#!/usr/bin/env bash
#
# mkv-shrink.sh - re-encodes the video of MKV files to 10-bit HEVC, as small
# as it can be while still passing measured quality limits, and replaces each
# original with its encode once the encode is checked.
#
# Only the video changes. Every audio and subtitle track, the chapters, fonts
# and other attachments are copied untouched; choosing which tracks to keep
# (dropping commentaries, other languages) is mkv-strip-tracks.sh's job, run
# before this one.
#
# Per file, by default:
#   0. Samples: up to 9 pieces of 10 seconds, spread over the film, are encoded
#      and measured at two settings each, a minute or two, to guess what the
#      whole would come to. Only a film whose guess is far (25 %) above what
#      --min-saving asks is left alone there; otherwise every block is measured
#      as below, and the samples count for nothing.
#   1. Blocks: the video is split at shot changes (ffmpeg's scdet) and at its
#      chapters into blocks of about --block-seconds, each ending on a cut.
#   2. Each block is encoded on its own at a constant-quality setting (NVENC's
#      CQ, or x265's CRF with --x265: higher is smaller) and the whole block is
#      compared with the original, one frame in --measure-every. The highest
#      setting that passes every limit wins, block by block, so easy stretches
#      get small and hard ones (dark, busy) keep the bits they need:
#        - VMAF (0-100, how close to the original a viewer finds it), counted
#          as the points lost against the block's own ceiling: the original
#          scored against itself, which is ~99 with motion but ~97.5 for still
#          pictures, so a fixed VMAF bar would fail still scenes even when
#          perfect. Each block may lose at most --max-loss points on average,
#          and its worst 2-second stretch at most --max-low-loss (about 6
#          points is where viewers start to notice a difference). A stretch,
#          not single frames: a half-second white flash whose faint paper
#          texture is smoothed away loses ~7 points at any setting, yet is not
#          what a viewer sees go wrong;
#        - CAMBI (banding, 0 = none; around 5 starts to be visible): at most
#          --cambi-max, or the original's own banding plus 0.5 when it already
#          has more.
#      The search starts at the previous block's setting and, from how far
#      each try lands from the limits, aims straight at the setting where
#      they are crossed (a secant search): usually two or three tries a
#      block. After each block the log estimates the time left for the
#      file's blocks, from the blocks this run has searched.
#   3. The chosen block encodes are joined (they are the result: no encode
#      again) with every other stream of the original.
#      A block may come out bigger than the same stretch of the original
#      (grain is costly to keep); only the total counts.
#   4. Rescued: a block nothing passes, even at CQ 4 (x265: CRF 6), is
#      searched again with looser limits (--rescue-loss on average, 6 points in
#      its worst 2 seconds; banding as before), so that one hard minute does not
#      cost the whole film. At most 1 block in 20 (and always one): with more,
#      the film is hard, not the block. The tag names the blocks.
#      With --flexible, a film that would not save enough within the limits
#      gets looser ones, for all its blocks: as little looser as it takes, and
#      never more than 5.8 points on average, just under what starts to show.
#      The samples tell how much; if the blocks then come out too big all the
#      same, or much smaller than asked, they say it better, and are searched
#      again from what was measured.
#   5. Left alone: a film with a block that cannot be rescued, or a total that
#      saves less than --min-saving percent.
# --crf N or --kbps N skip all that and encode the whole file at one setting.
#
# Then, for every file:
#   - Skipped if it carries the MKV_SHRINK tag this script writes (done
#     already), or if its video is already HEVC/AV1 from elsewhere.
#   - The encode goes to NAME.shrink-tmp.mkv beside the original and is
#     checked: HEVC video with every frame, the same tracks, the same duration,
#     audio stored beside the video it plays with, smaller, and decodes
#     without error. Only then it replaces the original
#     (one mv, so there is never a moment with neither file); it carries the
#     MKV_SHRINK tag recording how it was made. Failing a check, it is deleted
#     and the original kept.
#
# Interruptions: block work is kept in .NAME.chunks/ beside the video, so a
# rerun resumes at the block it was on; finished files are tagged and skipped.
# The same file, options, ffmpeg and GPU give the same result every time.
#
# Usage: mkv-shrink.sh [options] [FOLDER|FILE.mkv]...   (default: the current folder)
#
# A folder means the .mkv files directly in it; -r goes into subfolders too.

set -uo pipefail
export LC_NUMERIC=C LC_ALL=C

SCRIPT_DIR=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")

MAX_LOSS=1.5
MAX_LOW_LOSS=5
CAMBI_MAX=4
CAMBI_MARGIN=0.5
BLOCK_SECONDS=60
MEASURE_EVERY=3
MIN_SAVING=20
# A block that fails even at the lowest setting: the limits it gets then, and
# how many blocks may (percent, at least one).
RESCUE_LOSS=3
RESCUE_LOW_LOSS=6
RESCUE_PCT=5
# Samples first; the file is left alone when their estimate is this many
# percent over the most --min-saving allows.
SAMPLE=yes
SAMPLE_MARGIN=25
# --flexible: how far --max-loss may be raised for a film that needs it.
FLEXIBLE=no
FLEX_MAX_LOSS=5.8
FLEX_SLACK=8           # percent smaller than needed that is let be

MODE=analysis          # analysis | crf | kbps
FIXED_Q=""
KBPS=""
ENCODER=nvenc          # nvenc | x265
PRESET=slow
PRESET_SET=no
RECURSIVE=no
DRY_RUN=no
HDR=no                 # --hdr: HDR10 files are encoded (as HDR10)
NIGHT=no               # --night: the machine's power-saver profile while it runs
DROP_DYNAMIC=no        # --drop-dynamic: Dolby Vision / HDR10+ lose that layer
TMP_SUFFIX=.shrink-tmp.mkv
DURATION_TOLERANCE=${MKV_SHRINK_DURATION_TOLERANCE:-2}   # seconds; the tests set it negative to fail the check
MAX_AV_SKEW=5          # seconds; see av_skew
TAG_VERSION=2
THREADS=$(nproc 2>/dev/null || echo 4)
# Free space kept beyond what a file's work needs (bytes).
SPACE_MARGIN=${MKV_SHRINK_SPACE_MARGIN:-$((2 << 30))}

X265_PRESETS=(ultrafast superfast veryfast faster fast medium slow slower veryslow)

log() { printf '[mkv-shrink] %s\n' "$*" >&2; }
die() { log "ERROR: $1"; exit "${2:-1}"; }

usage() {
    cat <<HELP
Usage: ${0##*/} [options] [FOLDER|FILE.mkv]...

Re-encodes the video of every .mkv in the given folders (default: the
current one; -r for subfolders too) to 10-bit HEVC, as small as measured
quality allows, and replaces each original once the encode is checked.
Only the video changes: every other track is copied as it is
(mkv-strip-tracks.sh, run first, chooses which tracks to keep).

A few short samples are tried first (a minute or two at 1080p): a film they show
far from saving enough is left alone at once. The video is split at shot changes into blocks of ~$BLOCK_SECONDS s; each block
is encoded and compared, whole, with the original, and the smallest encode
that passes the limits below is kept. Files done are tagged and skipped on
the next run; an interrupted file resumes at its block, and a file the
analysis leaves alone is remembered (.NAME.chunks/verdict), so later runs with
the same settings skip it at once. The run ends with the skipped files,
grouped by why. Made to run
unattended: roughly an hour a 24-minute 1080p episode, most of it measuring.

Quality limits:
  --max-loss N       VMAF points each block may lose on average, against
                     the original scored against itself (default $MAX_LOSS;
                     ~6 is a just-noticeable difference)
  --max-low-loss N   VMAF points its worst 2-second stretch may lose
                     (default $MAX_LOW_LOSS)
  --cambi-max N      banding (CAMBI) at most N, unless the original already
                     has more (default $CAMBI_MAX)
  --rescue-loss N    a block that fails even at the lowest CQ may lose N on
                     average and $RESCUE_LOW_LOSS in its worst 2 s instead, for at most
                     $RESCUE_PCT% of the blocks (at least one); the tag names them
                     (default $RESCUE_LOSS; 0, or no more than --max-loss: never)
  --flexible         raise --max-loss for a film that would not save
                     --min-saving otherwise, by as little as it takes and to
                     $FLEX_MAX_LOSS at most (--max-low-loss with it, to 8 at most); a film
                     that does not need it keeps the limits. The tag tells
  --min-saving PCT   leave the file alone if it would shrink less than this
                     (default $MIN_SAVING)

Measuring:
  --block-seconds N  target block length (default $BLOCK_SECONDS)
  --measure-every N  score one frame in N (default $MEASURE_EVERY; 1 is exact
                     and ~1.5x slower)
  --no-sample        skip the samples: analyse every block, whatever they
                     would say (also of a file they made a run skip)

Encoder:
  --x265             encode with x265 on the CPU instead of NVENC on the
                     GPU: smaller at the same quality, many times slower
  --preset NAME      x265 preset (default $PRESET)

Skipping the analysis:
  --crf N            one setting for the whole file: NVENC CQ N, or x265
                     CRF N with --x265
  --kbps N           N kb/s for the whole file

Free space: before a file is started, its folder must have room for the
block work and the joined encode (about twice the file, less the saving
asked for, plus 2 GiB; with --crf/--kbps, the file's size plus 2 GiB), and
again before the join. Short of it, the file is counted as failed and left
untouched, and the run goes on. MKV_SHRINK_SPACE_MARGIN=BYTES changes the
2 GiB.

HDR:
  --hdr              also encode HDR10 video (PQ; 4K UHD remuxes included,
                     HEVC ones too), measured on a PU21 scale (light as the
                     eye sees steps in it) and banding on the PQ curve; the
                     HDR10 metadata (BT.2020, PQ, mastering display, MaxCLL)
                     is written in the encode and on the track. Needs
                     mkvpropedit (mkvtoolnix). Without --hdr every HDR file
                     is skipped. HLG and HDR in AV1 are always skipped.
                     Dolby Vision and HDR10+ are kept: their HDR10 base is
                     encoded, and the dynamic metadata is put back in the
                     new stream, frame for frame. Dolby Vision comes out as
                     profile 8.1 (profile 7 is made 8.1: its enhancement
                     layer is lost); an HDR10+ file also gets Dolby Vision
                     8.1 made from its HDR10+. Needs dovi_tool (and
                     hdr10plus_tool for HDR10+), github.com/quietvoid;
                     without them such files are skipped. DV with no HDR10
                     base (profile 5, 8.2, 8.4) is always skipped.
  --drop-dynamic     with --hdr: drop the Dolby Vision and HDR10+ metadata
                     instead, and encode plain HDR10.

Other:
  -r, --recursive    also go into subfolders
  --night            quiet: hold the system's power-saver profile (no turbo,
                     low clock) while this runs; the previous one comes back
                     at the end. Same result, but the measuring takes ~3x
                     longer. A file started without it can be resumed with
                     it, and the other way round
  -n, --dry-run      show the blocks each file would get, change nothing
  -h, --help         this text

Skipped always: files tagged as done, and SDR video already HEVC/AV1.
HELP
}

is_num() { [[ $1 =~ ^[0-9]+(\.[0-9]+)?$ ]]; }

ORIG_ARGS=("$@")
ROOTS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --max-loss|--max-low-loss|--rescue-loss|--cambi-max|--min-saving|--block-seconds|--measure-every|--crf|--kbps|--preset)
            [ $# -ge 2 ] || die "$1 needs a value"
            case "$1" in
                --max-loss) MAX_LOSS=$2 ;; --max-low-loss) MAX_LOW_LOSS=$2 ;;
                --rescue-loss) RESCUE_LOSS=$2 ;;
                --cambi-max) CAMBI_MAX=$2 ;; --min-saving) MIN_SAVING=$2 ;;
                --block-seconds) BLOCK_SECONDS=$2 ;; --measure-every) MEASURE_EVERY=$2 ;;
                --crf) FIXED_Q=$2; MODE=crf ;; --kbps) KBPS=$2; MODE=kbps ;;
                --preset) PRESET=$2; PRESET_SET=yes ;;
            esac
            shift ;;
        --x265) ENCODER=x265 ;;
        --no-sample) SAMPLE=no ;;
        --flexible) FLEXIBLE=yes ;;
        --hdr) HDR=yes ;;
        --drop-dynamic) DROP_DYNAMIC=yes ;;
        --night) NIGHT=yes ;;
        -r|--recursive) RECURSIVE=yes ;;
        -n|--dry-run) DRY_RUN=yes ;;
        -h|--help) usage; exit 0 ;;
        --) shift; ROOTS+=("$@"); break ;;
        -*) die "unknown option: $1 (see --help)" ;;
        *) ROOTS+=("$1") ;;
    esac
    shift
done
[ ${#ROOTS[@]} -gt 0 ] || ROOTS=(.)
[ -z "$FIXED_Q" ] || [ -z "$KBPS" ] || die "--crf and --kbps cannot go together"
for v in "$MAX_LOSS" "$MAX_LOW_LOSS" "$RESCUE_LOSS" "$CAMBI_MAX" "$MIN_SAVING"; do is_num "$v" || die "not a number: $v"; done
# Limits at least as loose already: nothing to raise.
[ "$FLEXIBLE" = no ] || awk -v l="$MAX_LOSS" -v f="$FLEX_MAX_LOSS" 'BEGIN { exit !(l > 0 && l < f) }' || FLEXIBLE=no
[[ $BLOCK_SECONDS =~ ^[1-9][0-9]*$ ]] || die "--block-seconds wants a whole number"
[[ $MEASURE_EVERY =~ ^[1-9][0-9]*$ ]] || die "--measure-every wants a whole number"
[ -z "$FIXED_Q" ] || [[ $FIXED_Q =~ ^[0-9]+$ && $FIXED_Q -le 51 ]] || die "--crf wants 0-51"
[ -z "$KBPS" ] || [[ $KBPS =~ ^[1-9][0-9]*$ ]] || die "--kbps wants a whole number, e.g. 8000"
[ "$DROP_DYNAMIC" = no ] || [ "$HDR" = yes ] || die "--drop-dynamic needs --hdr"
[[ $SPACE_MARGIN =~ ^[0-9]+$ ]] || die "MKV_SHRINK_SPACE_MARGIN wants a number of bytes"
[[ " ${X265_PRESETS[*]} " == *" $PRESET "* ]] || die "unknown x265 preset: $PRESET"
[ "$ENCODER" = x265 ] || [ "$PRESET_SET" = no ] || die "--preset is for x265 (--x265); NVENC has fixed settings"

missing=""
for t in ffmpeg ffprobe jq; do command -v "$t" >/dev/null || missing+=" $t"; done
[ -z "$missing" ] || die "missing:$missing (sudo dnf install${missing})"
if [ "$ENCODER" = nvenc ]; then
    # Listed is not enough: the driver and GPU must take a 10-bit HEVC encode.
    ffmpeg -nostdin -v error -f lavfi -i color=black:s=256x256:d=0.2 \
        -c:v hevc_nvenc -profile:v main10 -pix_fmt p010le -f null - 2>/dev/null ||
        die "the GPU encoder (hevc_nvenc, 10-bit) does not work here; --x265 uses the CPU"
else
    [[ $(ffmpeg -hide_banner -encoders 2>/dev/null) == *libx265* ]] || die "this ffmpeg has no libx265"
fi
if [ "$MODE" = analysis ] && [[ $(ffmpeg -hide_banner -filters 2>/dev/null) != *libvmaf* ]]; then
    die "this ffmpeg has no libvmaf, needed for the analysis; --crf or --kbps skip it"
fi

# shellcheck source=lib/hdr.sh
. "$SCRIPT_DIR/lib/hdr.sh"
if [ "$HDR" = yes ]; then
    command -v mkvpropedit >/dev/null || die "--hdr needs mkvpropedit to write the HDR metadata (sudo dnf install mkvtoolnix)"
    if [ "$MODE" = analysis ] && ! hdr_cambi_supported; then
        die "--hdr needs a libvmaf whose CAMBI takes eotf=pq (libvmaf 3.0+) to measure HDR banding"
    fi
fi

# Hours of work; GNOME would suspend an idle machine meanwhile.
if [ -z "${MKV_SHRINK_INHIBITED:-}" ] && [ "$DRY_RUN" = no ] && command -v systemd-inhibit >/dev/null; then
    MKV_SHRINK_INHIBITED=1 exec systemd-inhibit --what=sleep:idle --who=mkv-shrink \
        --why="Re-encoding videos" bash "${BASH_SOURCE[0]}" "${ORIG_ARGS[@]}"
fi

if [ "$NIGHT" = yes ] && [ "$DRY_RUN" = no ]; then
    # shellcheck source=lib/night.sh
    . "$SCRIPT_DIR/lib/night.sh"
    night_hold mkv-shrink || exit 1
fi

LOGDIR=$(mktemp -d -t mkv-shrink.XXXXXX) || die "cannot make a temporary folder"
# Temporary files of the libraries (the scoring logs) go in it too, so an
# interrupted run leaves none behind.
export TMPDIR=$LOGDIR
CURRENT_TMP=""
trap 'rm -rf -- "$LOGDIR"' EXIT
on_interrupt() {
    [ -n "$CURRENT_TMP" ] && rm -f -- "$CURRENT_TMP" "$CURRENT_TMP".*
    log "interrupted; the original is untouched, and a rerun resumes the block work"
    exit 130
}
trap on_interrupt INT TERM

human() { numfmt --to=iec --suffix=B --format='%.1f' "$1"; }

# free_bytes DIR: bytes free for us in DIR's filesystem.
free_bytes() { df -B1 --output=avail -- "$1" | tail -n 1 | tr -d ' '; }

# space_ok NEED DIR WHAT: 0 when DIR has NEED bytes free; otherwise says so
# (WHAT is what the space is for) and returns 1.
space_ok() {
    local have
    have=$(free_bytes "$2")
    [[ $have =~ ^[0-9]+$ ]] || { log "  FAILED: cannot tell the free space in $2; original kept"; return 1; }
    [ "$have" -lt "$1" ] || return 0
    log "  FAILED: not enough free space in $2 for $3: needs $(human "$1"), has $(human "$have"); original kept"
    return 1
}
calc() { awk "BEGIN { print $1 }"; }

# quiet CMD...: runs a command with its chatter kept in a log, shown only on failure.
quiet() {
    "$@" 2>"$LOGDIR/cmd.log" && return 0
    tail -n 5 "$LOGDIR/cmd.log" | sed 's/^/        /' >&2
    return 1
}

# Number of streams of TYPE in probe JSON (cover pictures do not count as video).
count_streams() {
    jq --arg t "$2" '[.streams[] | select(.codec_type == $t)
        | select($t != "video" or (.disposition.attached_pic // 0) == 0)] | length' <<<"$1"
}

duration_of() { jq -r '.format.duration // empty' <<<"$1"; }

# av_skew FILE V A: how far apart in time (seconds) FILE keeps streams V and A
# where they sit side by side: the largest gap between a packet of A and the
# last packet of V written before it. A well-muxed file stays under a second;
# a player that seeks lands on the video and finds no audio near it otherwise.
av_skew() {
    ffprobe -v error -show_entries packet=stream_index,pts_time -of csv=p=0 -- "$1" |
        awk -F, -v v="$2" -v a="$3" '
            $1 == v && $2 != "N/A" { t = $2; seen = 1 }
            $1 == a && $2 != "N/A" && seen { d = $2 - t; if (d < 0) d = -d; if (d > m) m = d }
            END { printf "%.1f\n", m }'
}

# The MKV_SHRINK tag, whatever case the container gave its key.
shrink_tag() { jq -r '(.format.tags // {}) | to_entries | map(select(.key | ascii_upcase == "MKV_SHRINK")) | .[0].value // empty' <<<"$1"; }

# ------------------------------------------------------------------ encoders

# The same settings for every try and the result, so the quality measured is
# the quality delivered.
# NVENC: slowest, best preset, two passes within the run, spatial adaptive
# quantising (dark, flat areas get more bits), 10-bit. Without -maxrate NVENC
# caps a constant-quality encode near 10 Mb/s, and quality stops rising.
# Temporal AQ and B-frames would help, but older GPUs (a GTX 1650 here)
# refuse them.
NVENC_OPTS=(-preset p7 -tune hq -rc vbr -multipass fullres -spatial-aq 1
    -profile:v main10 -pix_fmt p010le -maxrate 150M -bufsize 300M)
# x265: no SAO and a lighter deblock keep the fine grain and dither that hide
# banding (with them on, banding in dark scenes rose ~10x in tests); aq-mode 3
# gives dark, flat areas more bits.
X265_OPTS=(-preset "$PRESET" -pix_fmt yuv420p10le -x265-params "log-level=error:no-sao=1:deblock=-1,-1:aq-mode=3")

# Q_MIN is low on purpose: a block that passes only below the usual range
# (fine grain in a dark shot: one passed at NVENC CQ 9, ~58 Mb/s, against a
# 35 Mb/s original) gets the bits it needs, and the file's total decides
# (--min-saving). Blocks that pass higher never get there: the search goes
# below a setting only after that setting failed. NVENC's CQ 0
# means "the encoder chooses", not best.
if [ "$ENCODER" = nvenc ]; then
    CE_ENC_CODEC=hevc_nvenc CE_ENC_OPTS=("${NVENC_OPTS[@]}") CE_QNAME=CQ BASE_TITLE="NVENC (GPU)"
    Q_MIN=4 Q_MAX=32 Q_START=20
else
    CE_ENC_CODEC=libx265 CE_ENC_OPTS=("${X265_OPTS[@]}") CE_QNAME=CRF BASE_TITLE="x265 $PRESET"
    Q_MIN=6 Q_MAX=30 Q_START=18
fi
ENC_TITLE=$BASE_TITLE
# ce_quality_args Q: the constant-quality setting Q for the encoder in use.
ce_quality_args() {
    if [ "$ENCODER" = nvenc ]; then printf '%s\n' -cq "$1" -b:v 0; else printf '%s\n' -crf "$1"; fi
}

CE_MAX_LOSS=$MAX_LOSS CE_MAX_STRETCH_LOSS=$MAX_LOW_LOSS CE_CAMBI_MAX=$CAMBI_MAX
CE_CAMBI_MARGIN=$CAMBI_MARGIN CE_MEASURE_EVERY=$MEASURE_EVERY
# shellcheck source=lib/chunk-encode.sh
. "$SCRIPT_DIR/lib/chunk-encode.sh"

# set_encoder KIND [DROPPED]: the encoder options, measuring and SETTINGS
# for a file of KIND (sdr | hdr10; hdr10 needs STATIC_JSON). DROPPED names
# the dynamic HDR metadata the encode leaves out, for the tag.
set_encoder() {
    if [ "$ENCODER" = nvenc ]; then CE_ENC_OPTS=("${NVENC_OPTS[@]}"); else CE_ENC_OPTS=("${X265_OPTS[@]}"); fi
    CE_SCORE_PREP=format=yuv420p CE_CAMBI_EOTF="" ENC_TITLE=$BASE_TITLE
    local hdr=""
    if [ "$1" = hdr10 ]; then
        if [ "$ENCODER" = nvenc ]; then
            CE_ENC_OPTS+=("${HDR_NVENC_ARGS[@]}")
        else
            CE_ENC_OPTS[${#CE_ENC_OPTS[@]} - 1]+=":$(hdr_x265_params "$STATIC_JSON")"
        fi
        CE_SCORE_PREP=$(hdr_pu21_prep) CE_CAMBI_EOTF=pq
        ENC_TITLE+=", HDR10${2:+, dropped $2}${3:+, $3}"
        hdr=" hdr10 peak=$HDR_PEAK pu21 cambi=pq"
    fi
    # Everything that changes the result; earlier block work is reused only
    # if it was made with the same.
    SETTINGS="v$TAG_VERSION $CE_ENC_CODEC ${CE_ENC_OPTS[*]} loss=$MAX_LOSS stretch=$MAX_LOW_LOSS cambi=$CAMBI_MAX+$CAMBI_MARGIN every=$MEASURE_EVERY block=$BLOCK_SECONDS q=$Q_MIN-$Q_MAX rescue=$RESCUE_LOSS,$RESCUE_LOW_LOSS,$RESCUE_PCT% search=secant scdet=$CE_SCDET_THRESHOLD$hdr"
    # How far the limits are raised depends on the saving asked for.
    [ "$FLEXIBLE" = no ] || SETTINGS+=" flexible=$FLEX_MAX_LOSS saving=$MIN_SAVING"
}
set_encoder sdr

# ------------------------------------------------------------------ analysis

mmss() { awk -v t="$1" 'BEGIN { printf "%d:%02d", int(t / 60), int(t) % 60 }'; }
# eta_text SECONDS FRAMES LEFT: "about N min left for this file's blocks"
# LEFT frames at the pace of FRAMES in SECONDS; nothing when none are left.
eta_text() {
    awk -v s="$1" -v f="$2" -v l="$3" 'BEGIN {
        if (l <= 0 || f <= 0) exit
        m = int(s * l / f / 60 + 0.5)
        t = (m < 1 ? "under a minute" : "about " (m < 60 ? m " min" : int(m / 60) " h " sprintf("%02d", m % 60) " min"))
        print t " left for this file'"'"'s blocks" }'
}

# dyn_prepare SRC DIR FRAMES: the dynamic metadata to keep (KEEP_DV,
# KEEP_HP), taken from SRC into DIR once (a resume reuses it), and checked to
# cover FRAMES frames: it is matched to the encode frame by frame. Sets
# DYN_RPU, DYN_JSON. Non-zero (said why) when it cannot.
dyn_prepare() {
    local src=$1 dir=$2 frames=$3 f n
    if [ "$KEEP_HP" = yes ]; then
        f="$dir/hdr10plus.json"
        if [ ! -s "$f" ]; then
            hdr_hdr10plus_extract "$src" "$f.tmp" && ce_commit "$f.tmp" "$f" ||
                { rm -f -- "$f.tmp"; log "  could not read the HDR10+ metadata"; return 1; }
        fi
        n=$(hdr_hdr10plus_count "$f")
        [ "$n" = "$frames" ] || { log "  the HDR10+ metadata covers ${n:-no} frames, the video has $frames"; return 1; }
        DYN_JSON=$f
    fi
    if [ -n "$KEEP_DV" ]; then
        f="$dir/rpu.bin"
        if [ ! -s "$f" ]; then
            case $KEEP_DV in
                keep) hdr_dv_extract "$src" "$f.tmp" ;;
                convert) hdr_dv_extract "$src" "$f.tmp" convert ;;
                fromhp) hdr_dv_from_hdr10plus "$DYN_JSON" "$STATIC_JSON" "$f.tmp" ;;
            esac && ce_commit "$f.tmp" "$f" ||
                { rm -f -- "$f.tmp"; log "  could not get the Dolby Vision metadata"; return 1; }
        fi
        n=$(hdr_dv_count "$f")
        [ "$n" = "$frames" ] || { log "  the Dolby Vision metadata covers ${n:-no} frames, the video has $frames"; return 1; }
        DYN_RPU=$f
    fi
    [ -z "$DYN_RPU$DYN_JSON" ] || log "  dynamic metadata ready: ${DYN_RPU:+Dolby Vision}${DYN_RPU:+${DYN_JSON:+, }}${DYN_JSON:+HDR10+}, $frames frames"
}

# saving_ok BYTES VBPS DURATION: a video of BYTES saves MIN_SAVING % or more.
# Always when the source's bitrate is unknown.
saving_ok() {
    [ -z "$2" ] || awk -v t="$1" -v b="$2" -v d="$3" -v m="$MIN_SAVING" \
        'BEGIN { exit !(t <= b * d / 8 * (1 - m / 100)) }'
}
# What a verdict adds when the limits were raised as far as they go.
flex_note() { [ "$FLEXIBLE" = no ] || echo " even losing $FLEX_MAX_LOSS points"; }
saving_msg() { echo "the video would come to $(human "$1")$(flex_note), under $MIN_SAVING% less than now; the original stays"; }

# verdict_reason KIND: the short reason for the end-of-run list.
verdict_reason() {
    case $1 in
        limits) echo "fails the limits even at the lowest $CE_QNAME" ;;
        sample) echo "far from --min-saving, by its samples (--no-sample tries anyway)" ;;
        *) echo "saves less than --min-saving" ;;
    esac
}

# verdict KIND DATA MSG: the analysis leaves the file alone. The verdict is
# the same on every run with these settings, so it is kept in the work folder
# (only the key and the verdict, a few bytes): a rerun skips the file at once
# instead of analysing it again. KIND is limits, saving (DATA: the video's
# bytes) or sample (DATA: its estimated b/s); the last two are checked again,
# since MIN_SAVING is not in the settings.
verdict() {
    log "  skip: $3"
    SKIP_REASON=$(verdict_reason "$1")
    find "$CE_DIR" -mindepth 1 ! -name key -delete
    printf '%s %s\n%s\n' "$1" "$2" "$3" >"$CE_DIR/verdict.tmp" && ce_commit "$CE_DIR/verdict.tmp" "$CE_DIR/verdict"
    CE_DIR=""
}

# set_limits LOSS: the loss limits for this file's blocks (LOSS, LOW_LOSS):
# --max-loss and --max-low-loss, or looser with --flexible.
set_limits() {
    CE_MAX_LOSS=$MAX_LOSS CE_MAX_STRETCH_LOSS=$MAX_LOW_LOSS
    LOW_LOSS=$(ce_stretch_for "$1") LOSS=$1
    CE_MAX_LOSS=$LOSS CE_MAX_STRETCH_LOSS=$LOW_LOSS
}

# move_limits LOSS WHY: --flexible sets this file's limits to LOSS and has every
# block searched again. Kept in the work folder with what is known so far
# (FLEX_LO: the loosest limit found too strict; FLEX_HI: the strictest found
# to save enough; 0: none yet), for a resume. (Blocks first: cut short in
# between, they are only searched again, from the tries.)
move_limits() {
    local how=raised
    awk -v n="$1" -v l="$LOSS" 'BEGIN { exit !(n < l) }' && how=lowered
    ce_reopen
    printf '%s %s %s\n' "$1" "$FLEX_LO" "$FLEX_HI" >"$CE_DIR/limits.tmp" &&
        ce_commit "$CE_DIR/limits.tmp" "$CE_DIR/limits" || return 1
    set_limits "$1"
    log "  --flexible: $2; limits $how to loss <= $LOSS, worst 2 s <= $LOW_LOSS"
}

# can_loosen: --flexible has room left.
can_loosen() { [ "$FLEXIBLE" = yes ] && awk -v l="$LOSS" -v f="$FLEX_MAX_LOSS" 'BEGIN { exit !(l < f) }'; }
# loosened: the limits are looser than the ones asked for.
loosened() { awk -v l="$LOSS" -v m="$MAX_LOSS" 'BEGIN { exit !(l > m) }'; }
# can_tighten BYTES VBPS DURATION: the limits were raised further than it took:
# the video is over FLEX_SLACK percent smaller than it has to be, and limits
# strict enough to matter are untried.
can_tighten() {
    [ "$FLEXIBLE" = yes ] && loosened &&
        awk -v t="$1" -v b="$2" -v d="$3" -v m="$MIN_SAVING" -v s="$FLEX_SLACK" -v l="$LOSS" -v lo="$FLEX_LO" \
            'BEGIN { exit !(t < b * d / 8 * (1 - m / 100) * (1 - s / 100) && l - lo > 0.3001) }'
}

# target_bps VBPS: the most MIN_SAVING allows. With --flexible the limits are
# raised for a little less (3 %), since estimates miss.
target_bps() { calc "int($1 * (1 - $MIN_SAVING / 100) * $([ "$FLEXIBLE" = yes ] && echo 0.97 || echo 1))"; }

# limits_by_blocks VBPS N: after a search of all N blocks that came out too big
# or needlessly small: moves the limits to what the blocks' own tries say it
# takes, between FLEX_LO and FLEX_HI. Each round at least a quarter of that
# range goes, so it ends.
limits_by_blocks() {
    local i f q tries="" need l why="the blocks come out too big to save $MIN_SAVING%"
    for ((i = 0; i < $2; i++)); do
        ce_block "$i"
        for f in "$CE_DIR/b$i".q*.res; do
            q=${f##*.q}; q=${q%.res}
            tries+="$i $q $(cut -d' ' -f2-6 "$f") $CE_SECS"$'\n'
        done
    done
    read -r _ need _ < <(printf '%s' "$tries" |
        (CE_MAX_LOSS=$MAX_LOSS CE_MAX_STRETCH_LOSS=$MAX_LOW_LOSS
         ce_sample_estimate "$Q_MIN" "$Q_MAX" "$(target_bps "$1")" "$FLEX_MAX_LOSS"))
    [ "$FLEX_HI" != "$LOSS" ] || why="the blocks come out smaller than saving $MIN_SAVING% takes"
    l=$(awk -v n="${need:-none}" -v lo="$FLEX_LO" -v hi="$FLEX_HI" -v now="$LOSS" -v m="$MAX_LOSS" -v f="$FLEX_MAX_LOSS" 'BEGIN {
        x = (n == "none" ? f : n + 0)
        if (hi > 0 && hi - lo <= 0.3001) x = hi
        else if (hi > 0) {
            # Nothing strict tried yet: as asked for is a try too.
            a = (lo > 0 ? lo + (hi - lo) / 4 : m); b = hi - (hi - (lo > 0 ? lo : m)) / 4
            if (x < a) x = a; if (x > b) x = b
            x = int(x * 10 + 0.5) / 10; if (x < m) x = m
            if (x >= hi) x = (lo > 0 ? (lo + hi) / 2 : m)
        } else { if (x < now + 0.3) x = now + 0.3; if (x > f) x = f }
        printf "%.4g", x }')
    move_limits "$l" "$why"
}

# sample_hopeless BPS VBPS [PERCENT]: an estimate of BPS is over what MIN_SAVING
# allows of VBPS by more than PERCENT (SAMPLE_MARGIN).
sample_hopeless() {
    awk -v e="$1" -v b="$2" -v m="$MIN_SAVING" -v g="${3:-$SAMPLE_MARGIN}" \
        'BEGIN { exit !(e > b * (1 - m / 100) * (1 + g / 100)) }'
}
mbps() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 1e6 }'; }
sample_msg() { echo "by its samples the video would come to ~$(mbps "$1") Mb/s$(flex_note), and saving $MIN_SAVING% takes $(mbps "$(calc "$2 * (1 - $MIN_SAVING / 100)")"); the original stays"; }

# sample_film SRC VBPS DURATION: tries the samples and logs what they say.
# With --flexible, raises the limits when they say so. Returns 3 when the file
# is to be left alone (verdict given), 1 when the work folder cannot be written,
# else 0: also when the samples cannot be taken, for the blocks decide anyway.
sample_film() {
    local n k q q2 fps tries="" est need est_cap x cap=6
    [ "$SAMPLE" = yes ] && [ -n "$2" ] && [ -n "$3" ] || return 0
    # Blocks done already, or limits raised: the film was let through before.
    ! compgen -G "$CE_DIR/b*.done" >/dev/null && [ ! -e "$CE_DIR/limits" ] || return 0
    n=$(ce_sample_plan "$3")
    [ "$n" -gt 0 ] || return 0
    fps=$(ffprobe -v error -select_streams v:0 -show_entries stream=avg_frame_rate -of json -- "$1" |
        jq -r '.streams[0].avg_frame_rate' | awk -F/ '$1 > 0 { printf "%.6f", $1 / ($2 > 0 ? $2 : 1) }')
    [ -n "$fps" ] || return 0
    log "  trying $n samples of $CE_SAMPLE_SECONDS s..."
    for ((k = 0; k < n; k++)); do
        ce_sample "$k" "$n" "$3" "$fps"
        # Below the usual range first, then away from it on the side where
        # the limits are crossed.
        q=$((Q_START - 6))
        ce_sample_try "$k" "$q" || { log "  the samples broke off; going on without them"; return 0; }
        if [ "$(ce_result "s$k" "$q" 1)" = pass ]; then q2=$((q + 7)); else q2=$((q - 7)); fi
        [ "$q2" -ge "$Q_MIN" ] || q2=$Q_MIN
        ce_sample_try "$k" "$q2" || { log "  the samples broke off; going on without them"; return 0; }
        for x in "$q" "$q2"; do
            tries+="$k $x $(ce_result "s$k" "$x" 2) $(ce_result "s$k" "$x" 3) $(ce_result "s$k" "$x" 4) $(ce_result "s$k" "$x" 5) $(ce_result "s$k" "$x" 6) $CE_SECS"$'\n'
        done
    done
    # Past ~6 points the loss starts to be seen.
    [ "$FLEXIBLE" = no ] || cap=$FLEX_MAX_LOSS
    read -r est need est_cap < <(printf '%s' "$tries" | ce_sample_estimate "$Q_MIN" "$Q_MAX" "$(target_bps "$2")" "$cap")
    [[ $est =~ ^[0-9]+$ ]] || { log "  the samples gave no estimate; going on without them"; return 0; }
    log "  by the samples: ~$(mbps "$est") Mb/s within the limits, now $(mbps "$2")"
    if [ "$FLEXIBLE" = yes ]; then
        sample_hopeless "$est" "$2" 0 || return 0
        # Too much even at the last limit, but not by far: worth trying.
        if [ "$need" = none ] && ! sample_hopeless "$est_cap" "$2"; then need=$cap; fi
        if [ "$need" != none ]; then
            move_limits "$need" "too big by the samples to save $MIN_SAVING%" || return 1
            return 0
        fi
        est=$est_cap
    fi
    sample_hopeless "$est" "$2" || return 0
    if [ "$FLEXIBLE" = yes ]; then :
    elif [ "$need" != none ]; then
        log "  limits that might save enough, by the samples: --max-loss $need --max-low-loss $(ce_stretch_for "$need") (--flexible finds them by itself)"
    else
        log "  no limits under a visible loss (~6 points) would save enough, by the samples"
    fi
    verdict sample "$est" "$(sample_msg "$est" "$2")"
    return 3
}

# analyse SRC VBPS DURATION: block by block, into TMP. Returns 0 with the
# encode in TMP, 2 after a dry run's block list, 3 when the file is to be left
# alone (said why), 1 on failure.
analyse() {
    local src=$1 vbps=$2 dur=$3 n i q prev=$Q_START total=0 qs="" rescued="" n_rescued=0 max_rescued rescue_low t0 spent=0 spent_frames=0 frames eta round_done
    FLEX_LO=0 FLEX_HI=0
    set_limits "$MAX_LOSS"
    ce_open "$src" "$SETTINGS" || { log "  cannot make the work folder beside the file"; return 1; }
    if [ -s "$CE_DIR/verdict" ]; then
        local kind data
        read -r kind data <"$CE_DIR/verdict"
        if [ "$kind" = limits ] || { [ "$kind" = saving ] && ! saving_ok "$data" "$vbps" "$dur"; } ||
            { [ "$kind" = sample ] && [ "$SAMPLE" = yes ] && sample_hopeless "$data" "$vbps"; }; then
            local msg
            case $kind in
                limits) msg=$(sed -n 2p -- "$CE_DIR/verdict") ;;
                saving) msg=$(saving_msg "$data") ;;
                sample) msg=$(sample_msg "$data" "$vbps") ;;
            esac
            log "  skip: $msg (found by an earlier run with these settings; remove $CE_DIR to analyse it again)"
            SKIP_REASON=$(verdict_reason "$kind")
            CE_DIR=""; return 3
        fi
        # A lower --min-saving than when it was skipped, or --no-sample:
        # analyse it again.
        ce_close
        ce_open "$src" "$SETTINGS" || { log "  cannot make the work folder beside the file"; return 1; }
    fi
    [ "$CE_RESUMED" = no ] || log "  resuming earlier work"
    if [ -s "$CE_DIR/limits" ]; then
        read -r q FLEX_LO FLEX_HI <"$CE_DIR/limits"
        set_limits "$q"
        log "  --flexible had set the limits to loss <= $LOSS, worst 2 s <= $LOW_LOSS"
    fi
    if [ "$DRY_RUN" = no ]; then sample_film "$src" "$vbps" "$dur" || return $?; fi
    log "  finding shot changes..."
    ce_scan || { log "  the scan failed"; return 1; }
    ce_plan "$BLOCK_SECONDS" || { log "  could not plan the blocks"; return 1; }
    n=$(ce_blocks)
    log "  $(ce_frame_count) frames, $(wc -l <"$CE_DIR/cuts") shot changes, $n blocks of ~$BLOCK_SECONDS s"
    if [ "$DRY_RUN" = yes ]; then
        for ((i = 0; i < n; i++)); do
            ce_block "$i"
            log "    block $((i + 1)): $(mmss "$CE_T0") +$(printf '%.0f' "$CE_SECS") s"
        done
        [ "$CE_RESUMED" = yes ] || ce_close
        return 2
    fi
    dyn_prepare "$src" "$CE_DIR" "$(ce_frame_count)" || return 1
    log "  searching $CE_QNAME $Q_MIN-$Q_MAX ($ENC_TITLE): loss <= $LOSS, worst 2 s <= $LOW_LOSS, banding <= $CAMBI_MAX; 1 frame in $MEASURE_EVERY"
    frames=$(ce_frame_count)
    # One round, unless --flexible moves the limits on the way.
    while :; do
        prev=$Q_START total=0 qs="" rescued="" n_rescued=0 spent=0 spent_frames=0 round_done=yes
        max_rescued=$((n * RESCUE_PCT / 100))
        [ "$max_rescued" -ge 1 ] || max_rescued=1
        # Never tighter than the limit the other blocks have.
        rescue_low=$(awk -v r="$RESCUE_LOW_LOSS" -v l="$LOW_LOSS" 'BEGIN { print (r > l ? r : l) }')
        awk -v r="$RESCUE_LOSS" -v l="$LOSS" 'BEGIN { exit !(r > l) }' || max_rescued=0
        for ((i = 0; i < n; i++)); do
            ce_block "$i"
            q=$(ce_chosen "$i") eta=""
            if [ -z "$q" ] || { [ "$q" = none ] && [ "$n_rescued" -lt "$max_rescued" ]; }; then
                log "    block $((i + 1))/$n: $(mmss "$CE_T0") +$(printf '%.0f' "$CE_SECS") s"
                t0=$(date +%s)
                ce_self "$i" || { log "  could not score the original"; return 1; }
                if [ -z "$q" ]; then
                    ce_search "$i" "$prev" "$Q_MIN" "$Q_MAX" || { log "  the search broke off"; return 1; }
                    q=$(ce_chosen "$i")
                fi
                if [ "$q" = none ] && [ "$n_rescued" -lt "$max_rescued" ]; then
                    log "      fails even at $CE_QNAME $Q_MIN; rescue $((n_rescued + 1)) of at most $max_rescued, with loss <= $RESCUE_LOSS, worst 2 s <= $rescue_low"
                    ce_rescue "$i" "$RESCUE_LOSS" "$rescue_low" "$Q_MIN" "$Q_MAX" || { log "  the search broke off"; return 1; }
                    q=$(ce_chosen "$i")
                fi
                # Time left: the frames still to search at this run's pace so
                # far (blocks resumed from an earlier run took no time here).
                spent=$((spent + $(date +%s) - t0)) spent_frames=$((spent_frames + CE_LEN))
                eta=$(eta_text "$spent" "$spent_frames" "$((frames - CE_START - CE_LEN))")
            fi
            if [ "$q" = none ]; then
                if can_loosen; then
                    FLEX_LO=$LOSS
                    move_limits "$(awk -v l="$LOSS" -v f="$FLEX_MAX_LOSS" -v hi="$FLEX_HI" 'BEGIN { l *= 1.5; if (l > f) l = f; printf "%.3g", (hi > 0 ? hi : l) }')" "block $((i + 1)) fails the limits even at $CE_QNAME $Q_MIN" || return 1
                    round_done=no; break
                fi
                local why=""
                if ce_rescued "$i"; then why=", and the looser ones of a rescue"
                elif [ "$n_rescued" -gt 0 ]; then why=", after $n_rescued rescued (the most for $n blocks)"; fi
                verdict limits - "block $((i + 1)) fails the limits even at $CE_QNAME $Q_MIN$why; the original stays"
                return 3
            fi
            if ce_rescued "$i"; then n_rescued=$((n_rescued + 1)); rescued+="${rescued:+ }$((i + 1))"; fi
            local bytes
            bytes=$(ce_result "$i" "$q" 6)
            log "    block $((i + 1))/$n -> $CE_QNAME $q, $(awk -v b="$bytes" -v s="$CE_SECS" 'BEGIN { printf "%.1f", b * 8 / s / 1e6 }') Mb/s${eta:+; $eta}"
            total=$((total + bytes)); qs+="${qs:+ }$q"; prev=$q
        done
        [ "$round_done" = yes ] || continue
        if ! saving_ok "$total" "$vbps" "$dur"; then
            if can_loosen; then
                FLEX_LO=$LOSS
                limits_by_blocks "$vbps" "$n" || return 1
                continue
            fi
            verdict saving "$total" "$(saving_msg "$total")"
            return 3
        fi
        if can_tighten "$total" "$vbps" "$dur"; then
            FLEX_HI=$LOSS
            limits_by_blocks "$vbps" "$n" || return 1
            continue
        fi
        break
    done
    # Room for the joined file: the chosen blocks plus every other stream.
    local src_size need
    src_size=$(stat -c %s -- "$src")
    # Putting dynamic metadata back needs a second joined file and a raw copy of the video.
    need=$(awk -v t="$total" -v s="$src_size" -v b="$vbps" -v d="$dur" -v m="$SPACE_MARGIN" -v k="$([ -z "$DYN_RPU$DYN_JSON" ] || echo 1)" \
        'BEGIN { v = (b == "" ? 0 : b * d / 8); j = t + s - v; n = j + m + (k ? j + t : 0); printf "%.0f", (n < 0 ? 0 : n) }')
    space_ok "$need" "$(dirname -- "$TMP")" "the join" || return 1
    log "  joining $n blocks: video $(human "$total"), ~$(calc "int($total * 8 / $dur / 100000) / 10") Mb/s"
    TAG="v$TAG_VERSION; $ENC_TITLE; $CE_QNAME per block: $qs; limits loss<=$LOSS 2s<=$LOW_LOSS banding<=$CAMBI_MAX$(! loosened || echo " (flexible, from $MAX_LOSS and $MAX_LOW_LOSS)");${rescued:+ rescued blocks $rescued (loss<=$RESCUE_LOSS 2s<=$rescue_low);} 1/$MEASURE_EVERY frames; $(date +%F)"
    CURRENT_TMP=$TMP
    ce_join "$TMP" "$TAG" || { rm -f -- "$TMP"; CURRENT_TMP=""; log "  joining failed"; return 1; }
    EXPECT_FRAMES=$(ce_frame_count)
    return 0
}

# ------------------------------------------------------------------ per file

LOSS=$MAX_LOSS LOW_LOSS=$MAX_LOW_LOSS FLEX_LO=0 FLEX_HI=0   # the limits for the file at hand: set_limits, move_limits
DONE=0 SKIPPED=0 FAILED=0 SAVED=0 VHEIGHT=0 TMP="" TAG="" EXPECT_FRAMES="" STATIC_JSON='{"master":null,"cll":null}'
# Dynamic metadata kept: KEEP_DV keep | convert (profile 7) | fromhp (made
# from HDR10+) | ""; KEEP_HP yes | ""; DYN_RPU and DYN_JSON their files.
KEEP_DV="" KEEP_HP="" DYN_RPU="" DYN_JSON=""

# skip MSG: logs why the file is left alone and counts it.
# Skipped files, "REASON<tab>FILE", for the list at the end of the run;
# SKIP_REASON is how analyse says why it left a file alone.
SKIP_LIST=() SKIP_REASON="" CUR_FILE=""
# note_skip REASON: counts the current file as skipped, for REASON (short).
note_skip() { SKIPPED=$((SKIPPED + 1)); SKIP_LIST+=("$1"$'\t'"$CUR_FILE"); }
# skip REASON MSG: logs why the file is left alone (MSG) and counts it.
skip() { log "  skip: $2"; note_skip "$1"; }

# skip_summary: the skipped files grouped by reason, in the order the reasons
# first came up; files done already only counted (on a rerun they are most).
skip_summary() {
    [ ${#SKIP_LIST[@]} -gt 0 ] || return 0
    local -a order=()
    local -A files=() count=()
    local e r
    for e in "${SKIP_LIST[@]}"; do
        r=${e%%$'\t'*}
        [ -n "${count[$r]:-}" ] || { order+=("$r"); count[$r]=0; files[$r]=""; }
        count[$r]=$((count[$r] + 1))
        files[$r]+="${e#*$'\t'}"$'\n'
    done
    log "skipped:"
    for r in "${order[@]}"; do
        log "  $r: ${count[$r]}"
        [ "$r" = "done already" ] && continue
        while IFS= read -r e; do [ -z "$e" ] || log "    $e"; done <<<"${files[$r]}"
    done
}

# process FILE INDEX TOTAL
process() {
    local src=$1 tag="[$2/$3]" info start=$SECONDS
    CUR_FILE=$src SKIP_REASON=""
    TMP="${src%.*}$TMP_SUFFIX" EXPECT_FRAMES="" KEEP_DV="" KEEP_HP="" DYN_RPU="" DYN_JSON=""
    log "$tag $src"
    if [ -e "$TMP" ] && [ "$DRY_RUN" = no ]; then
        log "  removing a leftover encode from an interrupted run"
        rm -f -- "$TMP" "$TMP".*
    fi

    info=$(ffprobe -v error -show_streams -show_format -of json -- "$src") ||
        { log "  FAILED: ffprobe cannot read it"; FAILED=$((FAILED + 1)); return; }
    local done_tag
    done_tag=$(shrink_tag "$info")
    if [ -n "$done_tag" ]; then
        skip "done already" "done already ($done_tag)"
        # Power lost between the final rename and the clean-up leaves the
        # block work behind.
        local left
        left=$(ce_dir_for "$src")
        if [ -d "$left" ]; then
            if [ "$DRY_RUN" = yes ]; then log "  would remove leftover block work ($left)"
            else log "  removing leftover block work ($left)"; rm -rf -- "$left"; fi
        fi
        return
    fi

    # The main video: the first video stream that is not a cover picture.
    local vjson vcodec vbps dur
    vjson=$(jq -c '[.streams[] | select(.codec_type == "video" and (.disposition.attached_pic // 0) == 0)][0] // empty' <<<"$info")
    if [ -z "$vjson" ]; then skip "no video" "no video"; return; fi
    if [ "$(jq -r '.index' <<<"$vjson")" != "$(jq -r '[.streams[] | select(.codec_type == "video")][0].index' <<<"$info")" ]; then
        skip "cover picture before the video" "a cover picture comes before the video; not handled"; return
    fi
    vcodec=$(jq -r '.codec_name' <<<"$vjson")
    VHEIGHT=$(jq -r '.height // 0' <<<"$vjson")
    dur=$(duration_of "$info")
    # Matroska keeps per-track statistics in tags (BPS, or BPS-eng from older mkvmerge).
    vbps=$(jq -r '(.tags // {}) | to_entries | map(select(.key | test("^BPS(-|$)"))) | .[0].value // empty' <<<"$vjson")
    [ -n "$vbps" ] || vbps=$(jq -r '.bit_rate // empty' <<<"$vjson")
    [[ $vbps =~ ^[0-9]+$ ]] || vbps=""

    # HDR or not, looked at on every file: encoded as SDR, HDR would be
    # measured wrong and lose its colour description.
    local frames_json kind file_kind=sdr dropped="" kept="" dvrec dvp compat el hp=""
    frames_json=$(hdr_probe_frames "$src" 2>/dev/null) || frames_json='{}'
    kind=$(hdr_kind "$vjson" "$frames_json")
    if [ "$kind" = sdr ]; then
        case "$vcodec" in
            hevc|av1) skip "already HEVC/AV1" "video is already $vcodec (not by this script)"; return ;;
        esac
    elif [ "$HDR" = no ]; then
        skip "HDR (run with --hdr)" "HDR video ($kind); --hdr handles it"; return
    elif [ "$vcodec" = av1 ]; then
        skip "HDR in AV1 (not handled)" "HDR video in AV1; not handled"; return
    else
        case $kind in
            hlg) skip "HLG (not supported)" "HLG is not supported"; return ;;
            dolbyvision|hdr10plus)
                dvrec=$(hdr_dv_record "$vjson")
                read -r dvp compat el <<<"$dvrec"
                hdr_has_hdr10plus "$frames_json" && hp=yes
                # Dolby Vision profiles 5, 8.2 and 8.4 have no HDR10 picture
                # underneath (compatibility 1: 8.1; 6: profile 7).
                if [ "$(jq -r '.color_transfer // empty' <<<"$vjson")" != smpte2084 ] ||
                    { [ -n "$dvrec" ] && [ "$compat" != 1 ] && [ "$compat" != 6 ]; }; then
                    skip "Dolby Vision without an HDR10 base" "$kind with no HDR10 base layer"; return
                fi
                if [ "$DROP_DYNAMIC" = yes ]; then
                    dropped=${dvrec:+dolbyvision}; [ -z "$hp" ] || dropped+="${dropped:+ and }hdr10plus"
                elif [ "$vcodec" != hevc ]; then
                    skip "Dolby Vision/HDR10+ outside HEVC" "$kind in $vcodec; not handled (--drop-dynamic keeps the HDR10 base)"; return
                else
                    # Kept: carried over from the source after the encode.
                    local need_tools=dovi_tool
                    [ -z "$hp" ] || need_tools+=" hdr10plus_tool"
                    local t
                    for t in $need_tools; do
                        command -v "$t" >/dev/null ||
                            { skip "needs $need_tools" "keeping $kind needs $need_tools (github.com/quietvoid); --drop-dynamic drops it"; return; }
                    done
                    if [ -n "$dvrec" ] && [ "$compat" = 6 ]; then
                        KEEP_DV=convert kept="Dolby Vision 8.1 kept (from profile $dvp, enhancement layer dropped)"
                    elif [ -n "$dvrec" ]; then
                        KEEP_DV=keep kept="Dolby Vision 8.1 kept"
                    else
                        KEEP_DV=fromhp kept="Dolby Vision 8.1 from HDR10+"
                    fi
                    [ -z "$hp" ] || { KEEP_HP=yes; kept="HDR10+ kept, $kept"; }
                fi ;;
        esac
        file_kind=hdr10
        STATIC_JSON=$(hdr_static "$vjson" "$frames_json")
    fi
    set_encoder "$file_kind" "$dropped" "$kept"
    log "  video: $vcodec ${VHEIGHT}p$([ "$file_kind" = sdr ] || echo " HDR10")${vbps:+, $(calc "int($vbps / 100000) / 10") Mb/s}, $(mmss "$dur")"

    [ -z "$dropped" ] || log "  dropping the $dropped dynamic metadata; the HDR10 base is encoded"
    [ -z "$kept" ] || log "  the HDR10 base is encoded; $kept"
    [ "$file_kind" = sdr ] || log "  HDR10 metadata: mastering $(jq -c '.master // "none"' <<<"$STATIC_JSON"), light level $(jq -c '.cll // "none"' <<<"$STATIC_JSON")"

    # Room for the work before any of it starts: block encodes and the joined
    # file (block work already done counts as made), or the one encode.
    local src_size need work=0 cdir
    src_size=$(stat -c %s -- "$src")
    if [ "$MODE" = analysis ]; then
        cdir=$(ce_dir_for "$src")
        [ ! -d "$cdir" ] || work=$(du -sb -- "$cdir" | cut -f1)
        need=$(awk -v s="$src_size" -v p="$MIN_SAVING" -v m="$SPACE_MARGIN" -v w="$work" -v k="$([ -z "$kept" ] || echo 1)" \
            'BEGIN { n = s * (k ? 3 : 2) * (100 - p) / 100 + m - w; printf "%.0f", (n < 0 ? 0 : n) }')
    else
        need=$((src_size * $([ -z "$kept" ] && echo 1 || echo 3) + SPACE_MARGIN))
    fi
    if [ "$DRY_RUN" = yes ]; then
        log "  would need $(human "$need") free, has $(human "$(free_bytes "$(dirname -- "$src")")")"
    elif ! space_ok "$need" "$(dirname -- "$src")" "this file"; then
        FAILED=$((FAILED + 1)); return
    fi

    if [ "$MODE" = analysis ]; then
        analyse "$src" "$vbps" "$dur"
        case $? in
            0) ;;
            2) DONE=$((DONE + 1)); return ;;
            3) note_skip "$SKIP_REASON"; return ;;
            *) log "  FAILED: original kept; a rerun resumes the block work"; FAILED=$((FAILED + 1)); return ;;
        esac
    else
        local -a rate
        if [ "$MODE" = kbps ]; then
            rate=(-b:v "${KBPS}k"); TAG="v$TAG_VERSION; $ENC_TITLE; $KBPS kb/s; $(date +%F)"
        else
            mapfile -t rate < <(ce_quality_args "$FIXED_Q"); TAG="v$TAG_VERSION; $ENC_TITLE; $CE_QNAME $FIXED_Q; $(date +%F)"
        fi
        log "  setting: ${TAG#*; }"
        if [ "$DRY_RUN" = yes ]; then DONE=$((DONE + 1)); return; fi
        # The old track statistics would describe the old video; clear them.
        local -a clear_tags=()
        local key
        while read -r key; do
            [ -n "$key" ] && clear_tags+=(-metadata:s:v:0 "$key=")
        done < <(jq -r '(.tags // {}) | keys[] | select(test("^(BPS|NUMBER_OF_BYTES|NUMBER_OF_FRAMES|DURATION|_STATISTICS_)"))' <<<"$vjson")
        ce_covers "$src" "$LOGDIR" || { log "  FAILED: could not copy the cover pictures; original kept"; FAILED=$((FAILED + 1)); return; }
        if [ -n "$KEEP_DV$KEEP_HP" ]; then
            EXPECT_FRAMES=$(ffprobe -v error -count_packets -select_streams v:0 -show_entries stream=nb_read_packets -of json -- "$src" | jq -r '.streams[0].nb_read_packets')
            dyn_prepare "$src" "$LOGDIR" "$EXPECT_FRAMES" || { log "  FAILED: original kept"; FAILED=$((FAILED + 1)); return; }
        fi
        log "  encoding ($ENC_TITLE)..."
        CURRENT_TMP=$TMP
        # Cover pictures go back as attachments (CE_COVER_ARGS), not video.
        if ! ffmpeg -nostdin -hide_banner -loglevel error -stats -i "$src" \
            -map 0:V:0 -map '0:a?' -map '0:s?' -map '0:d?' -map '0:t?' \
            -c copy -c:v:0 "$CE_ENC_CODEC" "${CE_ENC_OPTS[@]}" "${rate[@]}" "${clear_tags[@]}" "${CE_COVER_ARGS[@]}" \
            -metadata MKV_SHRINK="$TAG" -max_muxing_queue_size 4096 -max_interleave_delta 0 -f matroska "$TMP"; then
            rm -f -- "$TMP"; CURRENT_TMP=""
            log "  FAILED: ffmpeg stopped with an error; original kept"
            FAILED=$((FAILED + 1)); return
        fi
    fi

    # The dynamic metadata back into the new video stream.
    if [ -n "$DYN_RPU$DYN_JSON" ]; then
        log "  putting the dynamic metadata back..."
        if ! { hdr_dynamic_inject "$TMP" "$TMP.dyn" "$DYN_RPU" "$DYN_JSON" && mv -f -- "$TMP.dyn" "$TMP"; }; then
            rm -f -- "$TMP" "$TMP".*; CURRENT_TMP=""
            log "  FAILED: could not put the dynamic metadata back; original kept${MODE/analysis/; a rerun resumes the block work}"
            FAILED=$((FAILED + 1)); return
        fi
    fi

    # Fresh, correct statistics for every track, when mkvtoolnix is around.
    if command -v mkvpropedit >/dev/null; then
        mkvpropedit --quiet --add-track-statistics-tags "$TMP" >/dev/null 2>&1 ||
            log "  note: mkvpropedit could not refresh the track statistics (harmless)"
    fi
    # The HDR10 colour description and metadata on the track, where players
    # look first (the encoder writes them in the stream too, where it can).
    if [ "$file_kind" = hdr10 ]; then
        local -a hdr_args
        mapfile -t hdr_args < <(hdr_mkvpropedit_args "$STATIC_JSON")
        if ! quiet mkvpropedit --quiet "$TMP" "${hdr_args[@]}"; then
            rm -f -- "$TMP"; CURRENT_TMP=""
            log "  FAILED: mkvpropedit could not write the HDR metadata; original kept${MODE/analysis/; a rerun resumes the block work}"
            FAILED=$((FAILED + 1)); return
        fi
    fi

    # Check the encode before it replaces anything.
    log "  checking the result..."
    local out problem="" t want got d_out out_size frames decode_ok=yes
    out=$(ffprobe -v error -show_streams -show_format -of json -- "$TMP") || problem="ffprobe cannot read the encode"
    if [ -z "$problem" ]; then
        [ "$(jq -r '[.streams[] | select(.codec_type == "video")][0].codec_name' <<<"$out")" = hevc ] ||
            problem="the encode's video is not HEVC"
    fi
    if [ -z "$problem" ]; then
        for t in video audio subtitle attachment; do
            want=$(count_streams "$info" "$t")
            got=$(count_streams "$out" "$t")
            [ "$want" -eq "$got" ] || { problem="$t tracks: expected $want, got $got"; break; }
        done
    fi
    if [ -z "$problem" ]; then
        d_out=$(duration_of "$out")
        awk -v a="$dur" -v b="$d_out" -v t="$DURATION_TOLERANCE" \
            'BEGIN { d = a - b; if (d < 0) d = -d; exit !(a != "" && b != "" && d <= t) }' ||
            problem="duration ${d_out:-?}s, original ${dur:-?}s"
    fi
    if [ -z "$problem" ] && [ "$file_kind" = hdr10 ]; then
        jq -e --argjson s "$STATIC_JSON" '[.streams[] | select(.codec_type == "video")][0]
            | .color_transfer == "smpte2084" and .color_primaries == "bt2020"
              and ($s.master == null or any(.side_data_list[]?; .side_data_type == "Mastering display metadata"))
              and (if $dv then any(.side_data_list[]?; .side_data_type == "DOVI configuration record"
                                   and .dv_profile == 8 and .dv_bl_signal_compatibility_id == 1)
                   else (any(.side_data_list[]?; .side_data_type == "DOVI configuration record") | not) end)' \
            --argjson dv "$([ -n "$DYN_RPU" ] && echo true || echo false)" <<<"$out" >/dev/null ||
            problem="HDR metadata missing in the encode"
    fi
    # Kept dynamic metadata: there, and for every frame.
    if [ -z "$problem" ] && [ -n "$DYN_RPU$DYN_JSON" ]; then
        local n_dyn
        if [ -n "$DYN_RPU" ]; then
            hdr_dv_extract "$TMP" "$TMP.check.rpu" && n_dyn=$(hdr_dv_count "$TMP.check.rpu") || n_dyn=""
            [ "$n_dyn" = "$EXPECT_FRAMES" ] || problem="Dolby Vision metadata for ${n_dyn:-no} frames, the video has $EXPECT_FRAMES"
        fi
        if [ -z "$problem" ] && [ -n "$DYN_JSON" ]; then
            hdr_hdr10plus_extract "$TMP" "$TMP.check.json" && n_dyn=$(hdr_hdr10plus_count "$TMP.check.json") || n_dyn=""
            [ "$n_dyn" = "$EXPECT_FRAMES" ] || problem="HDR10+ metadata for ${n_dyn:-no} frames, the video has $EXPECT_FRAMES"
        fi
        rm -f -- "$TMP.check.rpu" "$TMP.check.json"
    fi
    if [ -z "$problem" ] && [ -z "$(shrink_tag "$out")" ]; then problem="the MKV_SHRINK tag is missing"; fi
    if [ -z "$problem" ] && [ -n "$EXPECT_FRAMES" ]; then
        frames=$(ffprobe -v error -count_packets -select_streams v:0 -show_entries stream=nb_read_packets -of json -- "$TMP" | jq -r ".streams[0].nb_read_packets")
        [ "$frames" = "$EXPECT_FRAMES" ] || problem="$frames frames, the original has $EXPECT_FRAMES"
    fi
    if [ -z "$problem" ]; then
        # Audio stored next to the video it plays with, not minutes away.
        local vi ai skew
        vi=$(jq -r '[.streams[] | select(.codec_type == "video")][0].index' <<<"$out")
        ai=$(jq -r '[.streams[] | select(.codec_type == "audio")][0].index // empty' <<<"$out")
        if [ -n "$ai" ]; then
            skew=$(av_skew "$TMP" "$vi" "$ai")
            awk -v s="$skew" -v m="$MAX_AV_SKEW" 'BEGIN { exit !(s <= m) }' ||
                problem="audio and video are stored ${skew}s apart (at most ${MAX_AV_SKEW}s); players would lose the audio on seeks"
        fi
    fi
    if [ -z "$problem" ]; then
        # Every frame must decode: blocks are joined, and a bad join shows here.
        quiet ffmpeg -nostdin -v error -xerror -i "$TMP" -map 0:v:0 -f null - ||
            { problem="the video does not decode cleanly"; decode_ok=no; }
    fi
    out_size=$(stat -c %s -- "$TMP")
    if [ -z "$problem" ] && [ "$out_size" -ge "$src_size" ]; then
        problem="the encode ($(human "$out_size")) is not smaller than the original"
    fi
    if [ -n "$problem" ]; then
        rm -f -- "$TMP"; CURRENT_TMP=""
        local kept=""
        if [ "$MODE" = analysis ]; then
            # The blocks passed their own scoring; what failed is the join or
            # the mux, so a rerun after a fix only redoes those. Not when the
            # video does not decode: a bad block would fail every rerun.
            if [ "$decode_ok" = yes ]; then
                kept="; the block work is kept ($(human "$(du -sb -- "$CE_DIR" | cut -f1)")), a rerun reuses it"
            else
                ce_close
            fi
        fi
        log "  FAILED check: $problem; encode deleted, original kept$kept"
        FAILED=$((FAILED + 1)); return
    fi

    # One rename: the original is gone and the encode in place at the same moment.
    if ! mv -f -- "$TMP" "${src%.*}.mkv"; then
        CURRENT_TMP=""
        log "  FAILED: cannot replace the original; the encode is at $TMP"
        FAILED=$((FAILED + 1)); return
    fi
    CURRENT_TMP=""
    [ "${src%.*}.mkv" = "$src" ] || rm -f -- "$src"
    [ "$MODE" != analysis ] || ce_close
    SAVED=$((SAVED + src_size - out_size))
    DONE=$((DONE + 1))
    log "  done in $(( (SECONDS - start) / 60 )) min: $(human "$src_size") -> $(human "$out_size")"
}

FILES=()
for root in "${ROOTS[@]}"; do
    if [ -f "$root" ]; then
        FILES+=("$root")
    elif [ -d "$root" ]; then
        depth=(-maxdepth 1)
        [ "$RECURSIVE" = no ] || depth=()
        while IFS= read -r -d '' f; do FILES+=("$f"); done < <(
            find "$root" "${depth[@]}" -type f -iname '*.mkv' ! -name "*$TMP_SUFFIX" -print0 | sort -z)
    else
        log "skip: '$root' does not exist"
    fi
done
[ ${#FILES[@]} -gt 0 ] || die "no .mkv files found"

[ "$DRY_RUN" = no ] || log "dry run: nothing is changed"
for i in "${!FILES[@]}"; do
    process "${FILES[$i]}" "$((i + 1))" "${#FILES[@]}"
done

if [ "$DRY_RUN" = yes ]; then
    log "would encode $DONE, skip $SKIPPED, failed $FAILED"
else
    log "encoded $DONE, skipped $SKIPPED, failed $FAILED; saved $(human "$SAVED")"
fi
skip_summary
[ "$FAILED" -eq 0 ]
