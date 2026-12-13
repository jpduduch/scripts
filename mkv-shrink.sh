#!/usr/bin/env bash
#
# mkv-shrink.sh - re-encodes the video of MKV files to 10-bit HEVC, as small
# as it can be while still passing measured quality limits, drops commentary
# audio tracks, and replaces each original with its encode once the encode is
# checked.
#
# Everything else is copied untouched: the other audio tracks, subtitles,
# chapters, fonts and other attachments.
#
# Per file, by default (the analysis):
#   1. Scan: the whole video is decoded once, at 2 frames a second, measuring
#      brightness and motion. Test scenes are picked from that by fixed rules:
#      the darkest stretch (where banding shows; black screens excluded), the
#      one with the most motion, and the rest spread evenly through the video,
#      the first and last 5% left out.
#   2. Search: the scenes are encoded at x265 CRF values (a quality setting:
#      higher is smaller), by binary search, and each try is compared with the
#      original. The highest CRF that passes every limit wins:
#        - VMAF (0-100, how close to the original a viewer finds it), counted
#          as the points lost against the scene's own ceiling: the original
#          scored against itself, which is ~99 with motion but ~97.5 for a
#          still scene, so a fixed VMAF bar would fail still scenes even when
#          perfect. Every scene may lose at most --max-loss points on
#          average, and its worst 2-second stretch at most --max-low-loss
#          (about 6 points is where viewers start to notice a difference).
#          A stretch, not single frames: a half-second white flash whose faint
#          paper texture is smoothed away loses ~7 points at any CRF, yet is
#          not what a viewer sees go wrong;
#        - CAMBI (banding, 0 = none; around 5 starts to be visible): every
#          scene at most --cambi-max, or the original's own banding plus 0.5
#          when the original already has more.
#   3. Not worth it: no CRF passes, or the encode would save less than
#      --min-saving percent. The original is left alone.
# --crf N or --kbps N skip the analysis and use that setting on every file.
#
# Then, for every file:
#   - Skipped if the video is already HEVC or AV1.
#   - Commentary tracks are found by the Matroska "commentary" flag or a track
#     title with "comment" in it (also "comentário", "kommentar"). None found:
#     nothing is dropped. They would be the only audio: none is dropped.
#     Subtitle tracks marked the same way go with the commentary audio.
#   - The encode goes to NAME.shrink-tmp.mkv beside the original and is checked:
#     HEVC video, the expected track counts, the same duration, smaller than the
#     original. Only then it replaces the original (one mv, so there is never a
#     moment with neither file). Failing a check, it is deleted and the
#     original kept.
#
# The same file, options and ffmpeg give the same decision every time: scene
# picks, metrics and the search have no randomness.
#
# Needs free space for one encode beside the originals, and a few hundred MB
# in $TMPDIR for the test scenes. Rerunning is safe: finished files are HEVC
# and get skipped, and a leftover .shrink-tmp from an interrupted run is redone.
#
# Usage: mkv-shrink.sh [options] [FOLDER|FILE.mkv]...   (default: the current folder)
#
# A folder means the .mkv files directly in it; -r goes into subfolders too.

set -uo pipefail
export LC_NUMERIC=C LC_ALL=C

# Analysis defaults.
MAX_LOSS=1.5
MAX_LOW_LOSS=5
CAMBI_MAX=4
CAMBI_MARGIN=0.5
SAMPLES=6
SAMPLE_SECONDS=10
MIN_CRF=14
MAX_CRF=28
MIN_SAVING=20
# A stretch this dark on average (limited-range black is 16) is a black screen.
BLACK_LEVEL=22

MODE=analysis          # analysis | crf | kbps
FIXED_CRF=""
KBPS=""
PRESET=slow
RECURSIVE=no
KEEP_COMMENTARY=no
DRY_RUN=no
TMP_SUFFIX=.shrink-tmp.mkv
DURATION_TOLERANCE=2
COMMENTARY_RE='comment|coment[aá]rio|kommentar'
THREADS=$(nproc 2>/dev/null || echo 4)

X265_PRESETS=(ultrafast superfast veryfast faster fast medium slow slower veryslow)

log() { printf '[mkv-shrink] %s\n' "$*" >&2; }
die() { log "ERROR: $1"; exit "${2:-1}"; }

usage() {
    cat <<HELP
Usage: ${0##*/} [options] [FOLDER|FILE.mkv]...

Re-encodes the video of every .mkv in the given folders (default: the
current one; -r for subfolders too) to 10-bit HEVC, drops commentary audio tracks, and
replaces each original with its encode once the encode is checked.

By default each file is analysed first: test scenes (the darkest, the most
motion, others spread out) are encoded at several CRF values and compared with
the original, and the smallest encode that passes the limits below is used.
A file no setting passes, or that would barely shrink, is left alone.
Made to run unattended (overnight): with the defaults a 24-minute 1080p
episode takes roughly 15 minutes of analysis and an hour of encoding.

Quality limits (analysis):
  --max-loss N       VMAF points each test scene may lose on average,
                     against the original scored against itself
                     (default $MAX_LOSS; ~6 is a just-noticeable difference)
  --max-low-loss N   VMAF points the worst 2-second stretch may lose
                     (default $MAX_LOW_LOSS)
  --cambi-max N      banding (CAMBI) at most N, unless the original
                     already has more (default $CAMBI_MAX)
  --samples N        test scenes (default $SAMPLES)
  --sample-seconds N length of each (default $SAMPLE_SECONDS)
  --min-saving PCT   leave the file alone if it would shrink less than this
                     (default $MIN_SAVING)

Skipping the analysis:
  --crf N            use x265 CRF N on every file
  --kbps N           use N kb/s on every file (8000 is safe for 1080p anime)

Other:
  -r, --recursive    also go into subfolders
  --preset NAME      x265 preset (default $PRESET; medium is ~2x faster,
                     a little bigger at the same quality)
  --keep-commentary  keep commentary audio tracks
  -n, --dry-run      analyse and show the decision, change nothing
  -h, --help         this text

Skipped always: video already HEVC/AV1. Safe to rerun after an interruption.
HELP
}

is_num() { [[ $1 =~ ^[0-9]+(\.[0-9]+)?$ ]]; }

ORIG_ARGS=("$@")
ROOTS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --max-loss|--max-low-loss|--cambi-max|--samples|--sample-seconds|--min-saving|--crf|--kbps|--preset)
            [ $# -ge 2 ] || die "$1 needs a value"
            case "$1" in
                --max-loss) MAX_LOSS=$2 ;; --max-low-loss) MAX_LOW_LOSS=$2 ;;
                --cambi-max) CAMBI_MAX=$2 ;; --samples) SAMPLES=$2 ;;
                --sample-seconds) SAMPLE_SECONDS=$2 ;; --min-saving) MIN_SAVING=$2 ;;
                --crf) FIXED_CRF=$2; MODE=crf ;; --kbps) KBPS=$2; MODE=kbps ;;
                --preset) PRESET=$2 ;;
            esac
            shift ;;
        --keep-commentary) KEEP_COMMENTARY=yes ;;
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
[ -z "$FIXED_CRF" ] || [ -z "$KBPS" ] || die "--crf and --kbps cannot go together"
for v in "$MAX_LOSS" "$MAX_LOW_LOSS" "$CAMBI_MAX" "$MIN_SAVING"; do is_num "$v" || die "not a number: $v"; done
[[ $SAMPLES =~ ^[1-9][0-9]*$ ]] || die "--samples wants a whole number"
[[ $SAMPLE_SECONDS =~ ^[1-9][0-9]*$ ]] || die "--sample-seconds wants a whole number"
[ -z "$FIXED_CRF" ] || [[ $FIXED_CRF =~ ^[0-9]+$ && $FIXED_CRF -le 51 ]] || die "--crf wants 0-51"
[ -z "$KBPS" ] || [[ $KBPS =~ ^[1-9][0-9]*$ ]] || die "--kbps wants a whole number, e.g. 8000"
[[ " ${X265_PRESETS[*]} " == *" $PRESET "* ]] || die "unknown x265 preset: $PRESET"

missing=""
for t in ffmpeg ffprobe jq; do command -v "$t" >/dev/null || missing+=" $t"; done
[ -z "$missing" ] || die "missing:$missing (sudo dnf install${missing})"
[[ $(ffmpeg -hide_banner -encoders 2>/dev/null) == *libx265* ]] || die "this ffmpeg has no libx265"
if [ "$MODE" = analysis ] && [[ $(ffmpeg -hide_banner -filters 2>/dev/null) != *libvmaf* ]]; then
    die "this ffmpeg has no libvmaf, needed for the analysis; --crf or --kbps skip it"
fi

# Hours of work; GNOME would suspend an idle machine meanwhile.
if [ -z "${MKV_SHRINK_INHIBITED:-}" ] && command -v systemd-inhibit >/dev/null; then
    MKV_SHRINK_INHIBITED=1 exec systemd-inhibit --what=sleep:idle --who=mkv-shrink \
        --why="Re-encoding videos" bash "${BASH_SOURCE[0]}" "${ORIG_ARGS[@]}"
fi

WORK=$(mktemp -d -t mkv-shrink.XXXXXX) || die "cannot make a temporary folder"
CURRENT_TMP=""
trap 'rm -rf -- "$WORK"' EXIT
on_interrupt() {
    [ -n "$CURRENT_TMP" ] && rm -f -- "$CURRENT_TMP"
    log "interrupted; the file being worked on was left as it was"
    exit 130
}
trap on_interrupt INT TERM

human() { numfmt --to=iec --suffix=B --format='%.1f' "$1"; }
calc() { awk "BEGIN { print $1 }"; }
ge() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a >= b) }'; }

# The same x265 settings for the test scenes and the real encode, so the
# quality measured is the quality delivered.
# No SAO and a lighter deblock keep the fine grain and dither that hide banding
# (with them on, banding in dark scenes rose ~10x in tests); aq-mode 3 gives
# dark, flat areas more bits.
X265_OPTS=(-preset "$PRESET" -pix_fmt yuv420p10le -x265-params "log-level=error:no-sao=1:deblock=-1,-1:aq-mode=3")

# Number of streams of TYPE in probe JSON (cover pictures do not count as video).
count_streams() {
    jq --arg t "$2" '[.streams[] | select(.codec_type == $t)
        | select($t != "video" or (.disposition.attached_pic // 0) == 0)] | length' <<<"$1"
}

duration_of() { jq -r '.format.duration // empty' <<<"$1"; }

# ------------------------------------------------------------------ analysis

# pick_scenes FILE DURATION: prints "start<TAB>why" per test scene, by time.
pick_scenes() {
    local src=$1 dur=$2 len=$SAMPLE_SECONDS
    if awk -v d="$dur" -v l="$len" 'BEGIN { exit !(d <= l * 2) }'; then
        printf '0\twhole video (short)\n'; return
    fi
    ffmpeg -nostdin -hide_banner -threads 0 -i "$src" -map 0:v:0 \
        -vf "fps=2,scale=480:-2,signalstats,metadata=print:file=-" -f null - 2>/dev/null |
    awk -v L="$len" -v lo="$(calc "$dur * 0.05")" -v hi="$(calc "$dur * 0.95")" \
        -v n="$SAMPLES" -v black="$BLACK_LEVEL" '
        /^frame:/ { for (i = 1; i <= NF; i++) if ($i ~ /^pts_time:/) t = substr($i, 10) + 0
                    w = int(t / L); next }
        /signalstats\.YAVG=/ { sub(/.*=/, ""); ya[w] += $0; c[w]++; next }
        /signalstats\.YDIF=/ { sub(/.*=/, ""); yd[w] += $0; next }
        END {
            for (w in c) if (w * L >= lo && (w + 1) * L <= hi) ok[w + 0] = 1
            k = 0
            # Darkest, black screens excluded; ties go to the earlier one.
            best = -1
            for (w in ok) { a = ya[w] / c[w]
                if (a >= black && (best < 0 || a < bv || (a == bv && w + 0 < best))) { best = w + 0; bv = a } }
            if (best >= 0 && k < n) { used[best] = 1; k++; printf "%d\tdarkest (brightness %.0f)\n", best * L, bv }
            # Most motion.
            best = -1
            for (w in ok) if (!((w + 0) in used)) { d = yd[w] / c[w]
                if (best < 0 || d > bm || (d == bm && w + 0 < best)) { best = w + 0; bm = d } }
            if (best >= 0 && k < n) { used[best] = 1; k++; printf "%d\tmost motion\n", best * L }
            # The rest spread evenly.
            rest = n - k
            for (j = 1; j <= rest; j++) {
                target = lo + (hi - lo) * j / (rest + 1); best = -1
                for (w in ok) if (!((w + 0) in used)) {
                    d = w * L + L / 2 - target; if (d < 0) d = -d
                    if (best < 0 || d < bd || (d == bd && w + 0 < best)) { best = w + 0; bd = d } }
                if (best >= 0) { used[best] = 1; printf "%d\tspread\n", best * L }
            }
        }' | sort -n
}

# Test scenes are read straight from the original each time, decoded from the
# keyframe before them (cutting them out with -c copy would start them on frames
# that lean on frames left behind, and the comparison would slip out of step).
scene_input() { SCENE_IN=(-ss "${SCENES[$1]}" -t "$SCENE_LEN" -i "$SRC_FILE"); }

# quiet CMD...: runs ffmpeg with its chatter kept in a log, shown only on failure.
quiet() {
    "$@" 2>"$WORK/ffmpeg.log" && return 0
    tail -n 5 "$WORK/ffmpeg.log" | sed 's/^/      /' >&2
    return 1
}

# vmaf DIST I JSON: VMAF and CAMBI of DIST (a file, or "" for the original
# itself) against test scene I, per frame, into JSON.
vmaf() {
    local model="" dist
    local -a d_in
    [ "$VHEIGHT" -le 1440 ] || model="model='version=vmaf_4k_v0.6.1':"
    scene_input "$2"
    if [ -n "$1" ]; then d_in=(-i "$1"); else d_in=("${SCENE_IN[@]}"); fi
    # Frames are paired by timestamp; renumbering both sides by frame index
    # keeps millisecond rounding in the original from pairing neighbours.
    quiet ffmpeg -nostdin -v error "${d_in[@]}" "${SCENE_IN[@]}" -lavfi \
        "[0:v]setpts=N/FRAME_RATE/TB,format=yuv420p[d];[1:v]setpts=N/FRAME_RATE/TB,format=yuv420p[r];[d][r]libvmaf=${model}n_threads=$THREADS:feature=name=cambi:log_fmt=json:log_path=$3" \
        -f null -
}

# try_crf CRF: encodes the test scenes at CRF and scores them. Sets
# OK[CRF] (yes/no), KBPS_AT[CRF] and logs one line.
declare -A OK KBPS_AT
try_crf() {
    local crf=$1 i n=${#SCENES[@]} worst=0 low=0 bytes=0 secs=0 cambi_bad="" fail=""
    for ((i = 0; i < n; i++)); do
        local enc="$WORK/s$i.crf$crf.mkv" js="$WORK/s$i.crf$crf.json" self="$WORK/s$i.src.json" loss stretch cambi limit
        scene_input "$i"
        quiet ffmpeg -nostdin -v error -y "${SCENE_IN[@]}" -map 0:v:0 -c:v libx265 "${X265_OPTS[@]}" -crf "$crf" "$enc" ||
            { log "    could not encode a test scene"; return 1; }
        vmaf "$enc" "$i" "$js" || { log "    could not score a test scene"; return 1; }
        # Points lost against the original scored against itself, per frame,
        # then the worst 2-second (48-frame) average.
        stretch=$(jq -s '.[0].frames as $s | .[1].frames as $e
            | range(0; [($s | length), ($e | length)] | min) | $s[.].metrics.vmaf - $e[.].metrics.vmaf' \
            "$self" "$js" | awk -v w=48 '
            { v[NR] = $1 }
            END { if (NR < w) w = NR; s = 0; best = -1e9
                  for (i = 1; i <= NR; i++) { s += v[i]; if (i > w) s -= v[i - w]
                      if (i >= w && s / w > best) best = s / w }
                  print (NR ? best : 0) }')
        low=$(awk -v a="$low" -v b="$stretch" 'BEGIN { print (b > a ? b : a) }')
        loss=$(jq -n --slurpfile s "$self" --slurpfile e "$js" \
            '$s[0].pooled_metrics.vmaf.mean - $e[0].pooled_metrics.vmaf.mean')
        cambi=$(jq '.pooled_metrics.cambi.mean' "$js")
        bytes=$((bytes + $(stat -c %s "$enc")))
        secs=$(calc "$secs + $(ffprobe -v error -show_entries format=duration -of csv=p=0 "$enc")")
        worst=$(awk -v a="$worst" -v b="$loss" 'BEGIN { print (b > a ? b : a) }')
        limit=$(awk -v m="$CAMBI_MAX" -v s="${SRC_CAMBI[$i]}" -v g="$CAMBI_MARGIN" 'BEGIN { print (s + g > m ? s + g : m) }')
        ge "$limit" "$cambi" || cambi_bad+="${cambi_bad:+, }scene $((i + 1)) $(printf '%.1f' "$cambi") > $(printf '%.1f' "$limit")"
        CAMBI_AT[$crf]=$(awk -v a="${CAMBI_AT[$crf]:-0}" -v b="$cambi" 'BEGIN { print (b > a ? b : a) }')
    done
    KBPS_AT[$crf]=$(awk -v b="$bytes" -v s="$secs" 'BEGIN { printf "%d", b * 8 / s / 1000 }')
    ge "$MAX_LOSS" "$worst" || fail+="${fail:+; }loss $(printf '%.1f' "$worst") > $MAX_LOSS"
    ge "$MAX_LOW_LOSS" "$low" || fail+="${fail:+; }worst 2 s $(printf '%.1f' "$low") > $MAX_LOW_LOSS"
    [ -z "$cambi_bad" ] || fail+="${fail:+; }banding $cambi_bad"
    OK[$crf]=$([ -z "$fail" ] && echo yes || echo no)
    log "$(printf '    CRF %2d: VMAF loss %4.1f (worst 2 s %4.1f), banding %4.1f, ~%5.2f Mb/s  %s' \
        "$crf" "$worst" "$low" "${CAMBI_AT[$crf]}" "$(calc "${KBPS_AT[$crf]} / 1000")" \
        "$([ -z "$fail" ] && echo pass || echo "fail: $fail")")"
}

# analyse FILE DURATION: sets CHOSEN_CRF, or leaves it empty and says why.
analyse() {
    local src=$1 dur=$2 i start why
    local -a ceil=()
    CHOSEN_CRF=""
    rm -rf -- "${WORK:?}"/*
    OK=() KBPS_AT=() CAMBI_AT=() SCENES=() SRC_CAMBI=()
    log "  analysing: scanning brightness and motion..."
    while IFS=$'\t' read -r start why; do
        [ -n "$start" ] || continue
        SCENES+=("$start")
        log "    scene $((${#SCENES[@]})): $(printf '%d:%02d' $((start / 60)) $((start % 60))), $why"
    done < <(pick_scenes "$src" "$dur")
    [ ${#SCENES[@]} -gt 0 ] || { log "  could not pick test scenes"; return 1; }

    SRC_FILE=$src SCENE_LEN=$SAMPLE_SECONDS
    [ "${SCENES[0]}" != 0 ] || [ ${#SCENES[@]} -ne 1 ] || SCENE_LEN=$(calc "$dur + 1")
    for i in "${!SCENES[@]}"; do
        # The original's own banding: an encode is not blamed for what was there.
        vmaf "" "$i" "$WORK/s$i.src.json" || { log "  could not score the original"; return 1; }
        SRC_CAMBI[$i]=$(jq '.pooled_metrics.cambi.mean' "$WORK/s$i.src.json")
        ceil+=("$(jq '.pooled_metrics.vmaf.mean' "$WORK/s$i.src.json")")
    done
    log "    original against itself: VMAF $(printf '%.1f ' "${ceil[@]}")| banding $(printf '%.1f ' "${SRC_CAMBI[@]}")"
    log "  searching CRF $MIN_CRF-$MAX_CRF for: VMAF loss <= $MAX_LOSS every scene, worst 2 s <= $MAX_LOW_LOSS, banding <= $CAMBI_MAX"

    local lo=$MIN_CRF hi=$MAX_CRF mid
    while [ "$lo" -le "$hi" ]; do
        mid=$(((lo + hi) / 2))
        try_crf "$mid" || return 1
        if [ "${OK[$mid]}" = yes ]; then CHOSEN_CRF=$mid; lo=$((mid + 1)); else hi=$((mid - 1)); fi
    done
    return 0
}

# ------------------------------------------------------------------ per file

DONE=0 SKIPPED=0 FAILED=0 SAVED=0
declare -A CAMBI_AT
SCENES=() SRC_CAMBI=() SCENE_IN=() VHEIGHT=0 SRC_FILE="" SCENE_LEN=0

# process FILE INDEX TOTAL
process() {
    local src=$1 tag="[$2/$3]" tmp info
    tmp="${src%.*}$TMP_SUFFIX"
    log "$tag $src"
    if [ -e "$tmp" ] && [ "$DRY_RUN" = no ]; then
        log "  removing a leftover encode from an interrupted run"
        rm -f -- "$tmp"
    fi

    info=$(ffprobe -v error -show_streams -show_format -of json -- "$src") ||
        { log "  FAILED: ffprobe cannot read it"; FAILED=$((FAILED + 1)); return; }

    # The main video: the first video stream that is not a cover picture.
    local vjson vcodec vbps dur
    vjson=$(jq -c '[.streams[] | select(.codec_type == "video" and (.disposition.attached_pic // 0) == 0)][0] // empty' <<<"$info")
    if [ -z "$vjson" ]; then log "  skip: no video"; SKIPPED=$((SKIPPED + 1)); return; fi
    if [ "$(jq -r '.index' <<<"$vjson")" != "$(jq -r '[.streams[] | select(.codec_type == "video")][0].index' <<<"$info")" ]; then
        log "  skip: a cover picture comes before the video; not handled"; SKIPPED=$((SKIPPED + 1)); return
    fi
    vcodec=$(jq -r '.codec_name' <<<"$vjson")
    VHEIGHT=$(jq -r '.height // 0' <<<"$vjson")
    dur=$(duration_of "$info")
    # Matroska keeps per-track statistics in tags (BPS, or BPS-eng from older mkvmerge).
    vbps=$(jq -r '(.tags // {}) | to_entries | map(select(.key | test("^BPS(-|$)"))) | .[0].value // empty' <<<"$vjson")
    [ -n "$vbps" ] || vbps=$(jq -r '.bit_rate // empty' <<<"$vjson")
    [[ $vbps =~ ^[0-9]+$ ]] || vbps=""

    case "$vcodec" in
        hevc|av1) log "  skip: video is already $vcodec"; SKIPPED=$((SKIPPED + 1)); return ;;
    esac
    log "  video: $vcodec ${VHEIGHT}p${vbps:+, $(calc "$vbps / 1000000") Mb/s}"

    # Commentary audio tracks, by flag or title.
    local -a drop=() drop_subs=()
    local n_audio idx title
    n_audio=$(count_streams "$info" audio)
    if [ "$KEEP_COMMENTARY" = no ]; then
        while IFS=$'\t' read -r idx title; do
            [ -n "$idx" ] || continue
            drop+=("$idx")
            log "  commentary track #$idx: ${title:-(flagged, no title)}"
        done < <(jq -r --arg re "$COMMENTARY_RE" '
            def title: (.tags // {}) | to_entries | map(select(.key | ascii_downcase | startswith("title"))) | .[0].value // "";
            .streams[] | select(.codec_type == "audio")
            | select((.disposition.comment // 0) == 1 or (title | test($re; "i")))
            | [.index, title] | @tsv' <<<"$info")
        if [ ${#drop[@]} -gt 0 ] && [ ${#drop[@]} -ge "$n_audio" ]; then
            log "  every audio track looks like commentary; keeping them all"
            drop=()
        fi
        [ ${#drop[@]} -gt 0 ] || log "  no commentary track to drop"
        # Subtitles of the commentary go with it; without the commentary audio
        # they caption nothing.
        if [ ${#drop[@]} -gt 0 ]; then
            while IFS=$'\t' read -r idx title; do
                [ -n "$idx" ] || continue
                drop_subs+=("$idx")
                log "  commentary subtitle #$idx: ${title:-(flagged, no title)}"
            done < <(jq -r --arg re "$COMMENTARY_RE" '
                def title: (.tags // {}) | to_entries | map(select(.key | ascii_downcase | startswith("title"))) | .[0].value // "";
                .streams[] | select(.codec_type == "subtitle")
                | select((.disposition.comment // 0) == 1 or (title | test($re; "i")))
                | [.index, title] | @tsv' <<<"$info")
        fi
    fi

    # The video setting.
    local -a rate=()
    case "$MODE" in
        kbps) rate=(-b:v "${KBPS}k"); log "  setting: $KBPS kb/s (--kbps, no analysis)" ;;
        crf) rate=(-crf "$FIXED_CRF"); log "  setting: CRF $FIXED_CRF (--crf, no analysis)" ;;
        analysis)
            if ! analyse "$src" "$dur"; then
                log "  FAILED: the analysis broke off; original kept"; FAILED=$((FAILED + 1)); return
            fi
            if [ -z "$CHOSEN_CRF" ]; then
                log "  skip: not even CRF $MIN_CRF passes the limits; the original stays"
                SKIPPED=$((SKIPPED + 1)); return
            fi
            local est=${KBPS_AT[$CHOSEN_CRF]}
            if [ -n "$vbps" ] && ! awk -v e="$est" -v s="$vbps" -v m="$MIN_SAVING" \
                'BEGIN { exit !(e * 1000 <= s * (1 - m / 100)) }'; then
                log "  skip: CRF $CHOSEN_CRF would give ~$(calc "$est / 1000") Mb/s, under $MIN_SAVING% less than now; the original stays"
                SKIPPED=$((SKIPPED + 1)); return
            fi
            rate=(-crf "$CHOSEN_CRF")
            log "  chosen: CRF $CHOSEN_CRF, ~$(calc "$est / 1000") Mb/s in the test scenes (the hardest ones; the whole video usually comes out smaller)"
            ;;
    esac
    if [ "$DRY_RUN" = yes ]; then DONE=$((DONE + 1)); return; fi

    local -a maps=(-map 0)
    for idx in "${drop[@]}" "${drop_subs[@]}"; do maps+=(-map "-0:$idx"); done
    # The old track statistics would describe the old video; clear them.
    local -a clear_tags=()
    local key
    while read -r key; do
        [ -n "$key" ] && clear_tags+=(-metadata:s:v:0 "$key=")
    done < <(jq -r '(.tags // {}) | keys[] | select(test("^(BPS|NUMBER_OF_BYTES|NUMBER_OF_FRAMES|DURATION|_STATISTICS_)"))' <<<"$vjson")

    log "  encoding (x265 $PRESET)..."
    CURRENT_TMP=$tmp
    local start=$SECONDS
    if ! ffmpeg -nostdin -hide_banner -loglevel error -stats -i "$src" "${maps[@]}" \
        -c copy -c:v:0 libx265 "${X265_OPTS[@]}" "${rate[@]}" "${clear_tags[@]}" \
        -max_muxing_queue_size 4096 -f matroska "$tmp"; then
        rm -f -- "$tmp"; CURRENT_TMP=""
        log "  FAILED: ffmpeg stopped with an error; original kept"
        FAILED=$((FAILED + 1)); return
    fi

    # Fresh, correct statistics for every track, when mkvtoolnix is around.
    if command -v mkvpropedit >/dev/null; then
        mkvpropedit --quiet --add-track-statistics-tags "$tmp" >/dev/null 2>&1 ||
            log "  note: mkvpropedit could not refresh the track statistics (harmless)"
    fi

    # Check the encode before it replaces anything.
    local out problem="" t want got d_out src_size out_size
    out=$(ffprobe -v error -show_streams -show_format -of json -- "$tmp") || problem="ffprobe cannot read the encode"
    if [ -z "$problem" ]; then
        [ "$(jq -r '[.streams[] | select(.codec_type == "video")][0].codec_name' <<<"$out")" = hevc ] ||
            problem="the encode's video is not HEVC"
    fi
    if [ -z "$problem" ]; then
        for t in video audio subtitle attachment; do
            want=$(count_streams "$info" "$t")
            [ "$t" = audio ] && want=$((want - ${#drop[@]}))
            [ "$t" = subtitle ] && want=$((want - ${#drop_subs[@]}))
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
    src_size=$(stat -c %s -- "$src"); out_size=$(stat -c %s -- "$tmp")
    if [ -z "$problem" ] && [ "$out_size" -ge "$src_size" ]; then
        problem="the encode ($(human "$out_size")) is not smaller than the original"
    fi
    if [ -n "$problem" ]; then
        rm -f -- "$tmp"; CURRENT_TMP=""
        log "  FAILED check: $problem; encode deleted, original kept"
        FAILED=$((FAILED + 1)); return
    fi

    # One rename: the original is gone and the encode in place at the same moment.
    if ! mv -f -- "$tmp" "${src%.*}.mkv"; then
        CURRENT_TMP=""
        log "  FAILED: cannot replace the original; the encode is at $tmp"
        FAILED=$((FAILED + 1)); return
    fi
    CURRENT_TMP=""
    [ "${src%.*}.mkv" = "$src" ] || rm -f -- "$src"
    SAVED=$((SAVED + src_size - out_size))
    DONE=$((DONE + 1))
    local vout
    vout=$(jq -r '[.streams[] | select(.codec_type == "video")][0] | (.tags // {}) | to_entries
        | map(select(.key | test("^BPS(-|$)"))) | .[0].value // empty' <<<"$out")
    log "  done in $(( (SECONDS - start) / 60 )) min: $(human "$src_size") -> $(human "$out_size")${vout:+, video $(calc "int($vout / 100000) / 10") Mb/s}"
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
[ "$FAILED" -eq 0 ]
