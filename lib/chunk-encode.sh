# chunk-encode.sh - splits a video at scene cuts into blocks, encodes each
# block on its own at a constant-quality setting, scores it against the
# original, and joins the chosen block encodes back into one video.
# Sourced, never executed. Used by mkv-shrink.sh and bd-encode.sh.
#
# Deterministic: cuts come from the scdet filter (frame-to-frame difference
# over a threshold) and the file's chapters; blocks are cut by frame number;
# the same file and settings give the same blocks, scores and choices.
#
# Work goes to a folder .NAME.chunks/ (beside the video unless told where), kept across runs so
# an interrupted file resumes at the block it was on. It is reused only when
# the settings and the video (size, mtime) are the same; otherwise rebuilt.
#
# The caller provides:
#   log MSG                 logging
#   quiet CMD...            runs a command, showing its stderr only on failure
#   ce_quality_args Q       prints the encoder arguments for quality Q
#   CE_ENC_CODEC, CE_ENC_OPTS (array)   the encoder and its fixed options
#   THREADS, VHEIGHT        CPU threads for VMAF; video height (4K model above 1440)
#   CE_MEASURE_EVERY        score one frame in this many
#   CE_MAX_LOSS, CE_MAX_STRETCH_LOSS, CE_CAMBI_MAX, CE_CAMBI_MARGIN   the limits
#   CE_JOIN_ARGS (array, optional)      extra ffmpeg output arguments for ce_join
#   CE_SCORE_PREP (optional)  filter each side goes through before VMAF
#                             (default format=yuv420p; mkv-shrink --hdr: PU21)
#   CE_CAMBI_EOTF (optional)  empty (default): CAMBI is measured in the same
#                             pass as VMAF, on the prepared frames. pq: CAMBI
#                             is measured in a second pass, on the untouched
#                             10-bit frames, with the PQ curve
#   CE_FFMPEG (optional)      the ffmpeg ce_score measures with (default:
#                             the one in PATH)

CE_SCDET_THRESHOLD=10
# Seeking a hair before a frame's timestamp lands exactly on that frame.
CE_EPS=0.010
CE_STRETCH_SECONDS=2
# Samples (ce_sample_plan): at most this many, this long, and never more than a
# tenth of the video. The tests shorten them.
CE_SAMPLES=9
: "${CE_SAMPLE_SECONDS:=10}"
[ -n "${CE_JOIN_ARGS+x}" ] || CE_JOIN_ARGS=()
: "${CE_SCORE_PREP:=format=yuv420p}" "${CE_CAMBI_EOTF:=}" "${CE_FFMPEG:=ffmpeg}"

# ce_dir_for SRC [PARENT]: the work folder ce_open uses for SRC (in PARENT,
# else beside SRC).
ce_dir_for() {
    local base
    base=$(basename -- "$1")
    printf '%s\n' "${2:-$(dirname -- "$1")}/.${base%.*}.chunks"
}

# ce_open SRC KEY [PARENT]: sets CE_SRC and CE_DIR (ce_dir_for); CE_RESUMED is
# yes when earlier work for the same video and KEY (the settings) is there to
# reuse.
ce_open() {
    local key
    CE_SRC=$1
    CE_DIR=$(ce_dir_for "$1" "${3:-}")
    key="$2|$(stat -c '%s %Y' -- "$1")"
    if [ -d "$CE_DIR" ] && [ "$(cat -- "$CE_DIR/key" 2>/dev/null)" = "$key" ]; then
        CE_RESUMED=yes
    else
        rm -rf -- "$CE_DIR"
        mkdir -p -- "$CE_DIR" || return 1
        printf '%s\n' "$key" >"$CE_DIR/key"
        CE_RESUMED=no
    fi
}

# ce_commit TMP FINAL: TMP flushed to disk, then renamed FINAL. Everything a
# resume trusts goes through here: after a power cut a renamed file could
# otherwise hold data that never reached the disk. Non-zero (FINAL left as
# it was) if either step fails.
ce_commit() { sync -- "$1" && mv -- "$1" "$2"; }

ce_close() { [ -n "${CE_DIR:-}" ] && rm -rf -- "$CE_DIR"; CE_DIR=""; }

# ce_scan: every frame's timestamp into frames (line N = frame N-1) and the
# frames where a new shot starts into cuts. One decode of the whole video.
ce_scan() {
    [ -s "$CE_DIR/frames" ] && [ -f "$CE_DIR/cuts" ] && return 0
    # metadata=add tags every frame, so print lists every frame, cut or not.
    ffmpeg -nostdin -hide_banner -threads 0 -i "$CE_SRC" -map 0:v:0 \
        -vf "scdet=threshold=$CE_SCDET_THRESHOLD,metadata=mode=add:key=ce:value=1,metadata=mode=print:file=-" \
        -f null - 2>/dev/null |
    awk -v F="$CE_DIR/frames.tmp" -v C="$CE_DIR/cuts.tmp" '
        /^frame:/ { for (i = 1; i <= NF; i++) if ($i ~ /^pts_time:/) t = substr($i, 10)
                    print t > F; n++; next }
        /lavfi\.scd\.time=/ { if (n > 1) print n - 1 > C }
        END { close(F); close(C) }' || return 1
    [ -s "$CE_DIR/frames.tmp" ] || return 1
    touch "$CE_DIR/cuts.tmp"
    ce_commit "$CE_DIR/cuts.tmp" "$CE_DIR/cuts" && ce_commit "$CE_DIR/frames.tmp" "$CE_DIR/frames"
}

ce_frame_count() { wc -l <"$CE_DIR/frames"; }

# ce_plan TARGET_SECONDS: blocks into plan, "first_frame frames" per line.
# Chapter starts always cut. Otherwise each block ends at the shot cut nearest
# TARGET seconds in, between half and one and a half times TARGET; with no cut
# there, it ends at the far bound.
ce_plan() {
    [ -s "$CE_DIR/plan" ] && return 0
    local chapters
    # Start times only (the titles come along after a comma).
    chapters=$(ffprobe -v error -show_chapters -show_entries chapter=start_time -of csv=p=0 -- "$CE_SRC" |
        cut -d, -f1 | tr '\n' ' ')
    awk -v target="$1" -v chapters="$chapters" -v eps="$CE_EPS" '
        FNR == NR { t[n++] = $1 + 0; next }
        { cut[$1 + 0] = 1 }
        END {
            # Chapter starts, as the first frame at or after them.
            m = split(chapters, ch, " ")
            # (one at the very start is no cut).
            for (k = 1; k <= m; k++) {
                if (ch[k] <= t[0] + eps) continue
                for (i = 1; i < n; i++) if (t[i] >= ch[k] - eps) { forced[i] = 1; break }
            }
            s = 0
            while (s < n) {
                lo = t[s] + target / 2; mid = t[s] + target; hi = t[s] + target * 1.5
                e = -1
                for (i = s + 1; i < n && t[i] <= hi; i++) if (i in forced) { e = i; break }
                if (e < 0) {
                    if (t[n - 1] <= hi) e = n
                    else {
                        best = -1
                        for (i = s + 1; i < n && t[i] <= hi; i++) {
                            if (!(i in cut) || t[i] < lo) continue
                            d = t[i] - mid; if (d < 0) d = -d
                            if (best < 0 || d < bd) { best = i; bd = d }
                        }
                        if (best < 0) { for (i = s + 1; i < n && t[i] <= hi; i++); best = i }
                        e = best
                    }
                }
                print s, e - s
                s = e
            }
        }' "$CE_DIR/frames" "$CE_DIR/cuts" >"$CE_DIR/plan.tmp" && ce_commit "$CE_DIR/plan.tmp" "$CE_DIR/plan"
}

ce_blocks() { wc -l <"$CE_DIR/plan"; }

# ce_block I: sets CE_START, CE_LEN (frames), CE_T0, CE_SECS and CE_IN, the
# input arguments that read exactly block I of the original.
ce_block() {
    local line fps
    line=$(sed -n "$(($1 + 1))p" "$CE_DIR/plan")
    CE_START=${line% *} CE_LEN=${line#* }
    CE_T0=$(sed -n "$((CE_START + 1))p" "$CE_DIR/frames")
    fps=$(awk 'NR == 1 { a = $1 } { b = $1 } END { print (NR > 1 ? (NR - 1) / (b - a) : 24) }' "$CE_DIR/frames")
    CE_SECS=$(awk -v l="$CE_LEN" -v f="$fps" 'BEGIN { printf "%.3f", l / f }')
    CE_FPS=$fps
    if [ "$CE_START" -eq 0 ]; then
        CE_IN=(-i "$CE_SRC")
    else
        CE_IN=(-ss "$(awk -v t="$CE_T0" -v e="$CE_EPS" 'BEGIN { printf "%.3f", t - e }')" -i "$CE_SRC")
    fi
}

# _ce_merge_cambi VLOG CLOG: CLOG's CAMBI scores added to the VMAF log VLOG
# (in place). libvmaf 3.2 names CAMBI with the PQ curve cambi_eotf_pq, 3.0
# cambi: either is taken, and written as cambi.
_ce_merge_cambi() {
    jq --slurpfile c "$2" 'def cam: to_entries | map(select(.key | startswith("cambi"))) | .[0].value;
        .pooled_metrics.cambi = ($c[0].pooled_metrics | cam)
        | .frames |= [range(length) as $i | .[$i] | .metrics.cambi = ($c[0].frames[$i].metrics | cam)]' \
        "$1" >"$1.m" && mv -- "$1.m" "$1"
}

# ce_score DIST JSON: VMAF and CAMBI of DIST (a file, or "" for the original
# itself) against the current block, one frame in CE_MEASURE_EVERY. Both sides
# are cut to the block's frames and renumbered by frame index, so frames pair up
# whatever their timestamps.
ce_score() {
    local model="" json=$2 vlog clog="" graph cut
    local -a d_in
    [ "$VHEIGHT" -le 1440 ] || model="model='version=vmaf_4k_v0.6.1':"
    if [ -n "$1" ]; then d_in=(-i "$1"); else d_in=("${CE_IN[@]}"); fi
    # The log path goes inside the filter graph, where a comma, colon, quote or
    # bracket in the video's folder name would break it: the log is written to
    # a temporary file with a plain name first, then moved beside the video.
    vlog=$(mktemp "${TMPDIR:-/tmp}/ce-vmaf.XXXXXX") || return 1
    case $vlog in *[!A-Za-z0-9/._-]*) rm -f -- "$vlog"; vlog=$(mktemp /tmp/ce-vmaf.XXXXXX) || return 1 ;; esac
    # One tick a frame, the same clock on both sides. Each side's own (a
    # millisecond in Matroska, finer in MP4) would round the times apart, and
    # frames would be compared with their neighbours.
    cut="trim=end_frame=$CE_LEN,settb=1/25,setpts=N"
    if [ -z "$CE_CAMBI_EOTF" ]; then
        graph="[0:v]$cut,$CE_SCORE_PREP[d];[1:v]$cut,$CE_SCORE_PREP[r];[d][r]libvmaf=${model}n_threads=$THREADS:n_subsample=$CE_MEASURE_EVERY:feature=name=cambi:log_fmt=json:log_path=$vlog"
        # -an -sn: ffmpeg would otherwise add the audio to the null output, and
        # decode it to the end of the film (26 s a try instead of 1, with DTS).
        quiet "$CE_FFMPEG" -nostdin -v error "${d_in[@]}" "${CE_IN[@]}" -lavfi "$graph" \
            -an -sn -f null - || { rm -f -- "$vlog"; return 1; }
    else
        # VMAF on the prepared frames; CAMBI (alone: no model) on the 10-bit
        # frames as they are, with the given transfer curve.
        clog=$(mktemp "${vlog%/*}/ce-cambi.XXXXXX") || { rm -f -- "$vlog"; return 1; }
        graph="[0:v]$cut,split[d0][d1];[1:v]$cut,split[r0][r1];[d0]$CE_SCORE_PREP[d];[r0]$CE_SCORE_PREP[r];[d][r]libvmaf=${model}n_threads=$THREADS:n_subsample=$CE_MEASURE_EVERY:log_fmt=json:log_path=$vlog[o1];[d1]format=yuv420p10le[dc];[r1]format=yuv420p10le[rc];[dc][rc]libvmaf=model='':n_threads=$THREADS:n_subsample=$CE_MEASURE_EVERY:feature='name=cambi\\:eotf=$CE_CAMBI_EOTF':log_fmt=json:log_path=$clog[o2]"
        if ! quiet "$CE_FFMPEG" -nostdin -v error "${d_in[@]}" "${CE_IN[@]}" -lavfi "$graph" \
            -map '[o1]' -map '[o2]' -f null - || ! _ce_merge_cambi "$vlog" "$clog"; then
            rm -f -- "$vlog" "$vlog.m" "$clog"; return 1
        fi
        rm -f -- "$clog"
    fi
    mv -- "$vlog" "$json.tmp" || { rm -f -- "$vlog"; return 1; }
    # Every frame of the block must have been compared, no more, no fewer.
    local got want
    got=$(jq '.frames | length' "$json.tmp")
    want=$(( (CE_LEN + CE_MEASURE_EVERY - 1) / CE_MEASURE_EVERY ))
    if [ "$got" -ne "$want" ] || [ "$(jq '[.frames[] | select(.metrics.cambi == null)] | length' "$json.tmp")" -ne 0 ]; then
        log "      scored $got frames, expected $want"
        rm -f -- "$json.tmp"; return 1
    fi
    ce_commit "$json.tmp" "$json"
}

# ce_self I: the original block scored against itself (the VMAF ceiling and
# its own banding), kept for every try on the block.
ce_self() {
    [ -s "$CE_DIR/b$1.self.json" ] || ce_score "" "$CE_DIR/b$1.self.json"
}

# ce_encode I Q: encodes the current block (ce_block I) at quality Q into
# b<I>.q<Q>.mkc, unless that is already there.
ce_encode() {
    local enc="$CE_DIR/b$1.q$2.mkc"
    [ -s "$enc" ] && return 0
    # In-band headers on every keyframe: blocks encoded apart then join cleanly.
    quiet ffmpeg -nostdin -v error -y "${CE_IN[@]}" -map 0:v:0 -frames:v "$CE_LEN" \
        -c:v "$CE_ENC_CODEC" "${CE_ENC_OPTS[@]}" $(ce_quality_args "$2") \
        -bsf:v dump_extra -f matroska "$enc.tmp" || { rm -f -- "$enc.tmp"; return 1; }
    local frames
    frames=$(ffprobe -v error -count_packets -select_streams v:0 -show_entries stream=nb_read_packets -of json -- "$enc.tmp" | jq -r ".streams[0].nb_read_packets")
    # (JSON: with HDR side data on the stream, csv would add fields.)
    if [ "$frames" != "$CE_LEN" ]; then
        log "      the encode has $frames frames, the block $CE_LEN"
        rm -f -- "$enc.tmp"; return 1
    fi
    ce_commit "$enc.tmp" "$enc"
}

# ce_try I Q: encodes block I at quality Q, scores it, and writes b<I>.q<Q>.res:
# "pass|fail loss stretch cambi limit bytes". Reuses an earlier result, whose
# encode may be gone: whoever wants it calls ce_encode.
ce_try() {
    local i=$1 q=$2 enc="$CE_DIR/b$1.q$2.mkc" res="$CE_DIR/b$1.q$2.res" js="$CE_DIR/b$1.q$2.json"
    [ -s "$res" ] && return 0
    ce_encode "$i" "$q" || return 1
    ce_score "$enc" "$js" || return 1
    local self="$CE_DIR/b$i.self.json" w
    w=$(awk -v f="$CE_FPS" -v s="$CE_STRETCH_SECONDS" -v m="$CE_MEASURE_EVERY" 'BEGIN { w = int(f * s / m + 0.5); print (w < 1 ? 1 : w) }')
    # Points lost against the original scored against itself: on average, and
    # over the worst stretch of CE_STRETCH_SECONDS.
    local loss stretch cambi src_cambi limit bytes verdict
    loss=$(jq -n --slurpfile s "$self" --slurpfile e "$js" '$s[0].pooled_metrics.vmaf.mean - $e[0].pooled_metrics.vmaf.mean')
    stretch=$(jq -s '.[0].frames as $s | .[1].frames as $e
        | range(0; [($s | length), ($e | length)] | min) | $s[.].metrics.vmaf - $e[.].metrics.vmaf' "$self" "$js" |
        awk -v w="$w" '{ v[NR] = $1 }
            END { if (NR < w) w = NR; s = 0; best = -1e9
                  for (i = 1; i <= NR; i++) { s += v[i]; if (i > w) s -= v[i - w]
                      if (i >= w && s / w > best) best = s / w }
                  print (NR ? best : 0) }')
    cambi=$(jq '.pooled_metrics.cambi.mean' "$js")
    src_cambi=$(jq '.pooled_metrics.cambi.mean' "$self")
    limit=$(awk -v m="$CE_CAMBI_MAX" -v s="$src_cambi" -v g="$CE_CAMBI_MARGIN" 'BEGIN { print (s + g > m ? s + g : m) }')
    bytes=$(stat -c %s -- "$enc")
    verdict=$(awk -v l="$loss" -v ml="$CE_MAX_LOSS" -v s="$stretch" -v ms="$CE_MAX_STRETCH_LOSS" \
        -v c="$cambi" -v mc="$limit" 'BEGIN { print (l <= ml && s <= ms && c <= mc ? "pass" : "fail") }')
    rm -f -- "$js"
    printf '%s %s %s %s %s %s\n' "$verdict" "$loss" "$stretch" "$cambi" "$limit" "$bytes" >"$res.tmp" &&
        ce_commit "$res.tmp" "$res"
}

# ce_result I Q FIELD: one field of a try's result (1 verdict ... 6 bytes).
ce_result() { awk -v f="$3" '{ print $f }' "$CE_DIR/b$1.q$2.res"; }

# ce_ratio I Q: how far a try is from the limits, the largest of loss/limit,
# worst-stretch/limit and banding/its limit: at most 1 when it passes.
ce_ratio() {
    awk -v ml="$CE_MAX_LOSS" -v ms="$CE_MAX_STRETCH_LOSS" '{
        r = $2 / ml; s = $3 / ms; c = $4 / $5
        if (s > r) r = s; if (c > r) r = c; printf "%.6f\n", r }' "$CE_DIR/b$1.q$2.res"
}

# The search is a secant search. log(ratio) rises nearly evenly as Q goes up
# (ratio itself bends upwards), so a straight line through two tries,
# on log(ratio), points close to the Q where the limits are crossed. The
# search tries the Q just below that point, draws the line again through the
# two tries nearest the crossing, and stops when a pass sits next to a fail.
# On real 1-minute blocks it takes 2-3 tries where steps of 2 took 3-8, and
# chooses the same Q (docs/superpowers/plans/2026-12-19-search-speed-experiment.md).
#
# CE_SLOPE: log(ratio) per Q step, for the first step of a block, before it
# has two tries of its own; afterwards each block starts from the slope the
# block before it measured (ce_secant_slope).
CE_SLOPE=0.2

# ce_secant_next MIN MAX SLOPE LAST: reads the block's tries so far, one
# "Q ratio pass|fail" per line, LAST the one just made. Prints "stop BEST"
# (BEST the highest Q that passed, or none) when the search is over, else
# "try Q QA QB", the next Q and the tries its line went through (QB empty:
# from QA with SLOPE). Shared with lib/tests/bench-search.sh.
ce_secant_next() {
    awk -v min="$1" -v max="$2" -v slope="$3" -v last="$4" '
        function lg(r) { return log(r > 0.01 ? r : 0.01) }
        { r[$1 + 0] = $2; ok[$1 + 0] = ($3 == "pass") }
        END {
            # P: the highest pass. F: the lowest fail above it. Scores are not
            # always in order with Q, so both come from every try.
            P = ""; F = ""
            for (q in ok) if (ok[q] && (P == "" || q + 0 > P)) P = q + 0
            for (q in ok) if (!ok[q] && (P == "" || q + 0 > P) && (F == "" || q + 0 < F)) F = q + 0
            if (P != "" && (P == max || F == P + 1)) { print "stop", P; exit }
            if (P == "" && F == min) { print "stop none"; exit }
            # The line: through the bracket when there is one; else through
            # the last try and the try nearest it; else from the last try
            # with the slope given.
            if (P != "" && F != "") { qa = P; qb = F }
            else {
                qa = last; qb = ""
                for (q in r) if (q + 0 != qa && (qb == "" || (q - qa) ^ 2 < (qb - qa) ^ 2 ||
                    ((q - qa) ^ 2 == (qb - qa) ^ 2 && q + 0 < qb))) qb = q + 0
            }
            sl = slope
            if (qb != "") { d = (lg(r[qb]) - lg(r[qa])) / (qb - qa); if (d > 0.01) sl = d }
            g = qa - lg(r[qa]) / sl
            # At most 8 steps at once, then the Q just below the crossing
            # (towards passing), inside the bracket and the range.
            if (g > qa + 8) g = qa + 8; if (g < qa - 8) g = qa - 8
            n = int(g); if (n > g) n--
            if (P != "" && n <= P) n = P + 1
            if (F != "" && n >= F) n = F - 1
            if (n < min) n = min; if (n > max) n = max
            if (n in r) { print "ce_secant_next: Q " n " was tried already" > "/dev/stderr"; exit 1 }
            print "try", n, qa, qb
        }'
}

# ce_secant_slope DEFAULT: the slope of a block's tries, "Q ratio" per line,
# from its lowest Q to its highest; DEFAULT when that is under 2 tries or
# not rising.
ce_secant_slope() {
    sort -n | awk -v s="$1" 'function lg(r) { return log(r > 0.01 ? r : 0.01) }
        { q[NR] = $1; r[NR] = lg($2) }
        END { sl = (NR > 1 ? (r[NR] - r[1]) / (q[NR] - q[1]) : 0); printf "%.6f\n", (sl > 0.01 ? sl : s) }'
}

# _ce_tries I [VERDICT]: block I's tries on disk, "Q ratio" (and "pass|fail"
# with VERDICT) per line.
_ce_tries() {
    local f q
    for f in "$CE_DIR/b$1".q*.res; do
        [ -e "$f" ] || continue
        q=${f##*.q}; q=${q%.res}
        printf '%s %s%s\n' "$q" "$(ce_ratio "$1" "$q")" "${2:+ $(ce_result "$1" "$q" 1)}"
    done
}

# _ce_block_slope I: the slope block I starts from: the one the blocks before
# it measured, each from the one before it (CE_SLOPE for the first). Worked
# out from the tries on disk, so a resumed run searches as one run would.
_ce_block_slope() {
    local j slope=$CE_SLOPE
    for ((j = 0; j < $1; j++)); do slope=$(_ce_tries "$j" | ce_secant_slope "$slope"); done
    printf '%s\n' "$slope"
}

# _ce_rejudge I: block I's tries on disk, passed or failed by the limits as they
# are now: they may have been looser or tighter when a try was made.
_ce_rejudge() {
    local i=$1 f
    for f in "$CE_DIR/b$i".q*.res; do
        [ -e "$f" ] || continue
        awk -v ml="$CE_MAX_LOSS" -v ms="$CE_MAX_STRETCH_LOSS" \
            '{ $1 = ($2 <= ml && $3 <= ms && $4 <= $5 ? "pass" : "fail"); print }' "$f" >"$f.tmp" &&
            ce_commit "$f.tmp" "$f" || return 1
    done
}

# ce_reopen: every block is to be searched again (the limits changed). The
# tries stay, so only settings not tried yet are encoded and measured.
ce_reopen() { rm -f -- "$CE_DIR"/b*.done "$CE_DIR"/b*.rescued; }

# ce_search I GUESS MIN MAX: the highest Q in MIN..MAX whose encode passes,
# starting at GUESS (the secant search above). Sets CE_Q, or leaves it empty
# when not even MIN passes. Logs one line per try.
ce_search() {
    local i=$1 q=$2 min=$3 max=$4 slope verb qa qb pass
    [ "$q" -ge "$min" ] || q=$min
    [ "$q" -le "$max" ] || q=$max
    _ce_rejudge "$i" || return 1
    slope=$(_ce_block_slope "$i")
    while :; do
        ce_try "$i" "$q" || return 1
        log "$(LC_ALL=C printf '      %s %2d: VMAF loss %4.2f, worst %ss %4.2f, banding %4.1f/%-4.1f %6.2f Mb/s  %s' \
            "$CE_QNAME" "$q" "$(ce_result "$i" "$q" 2)" "$CE_STRETCH_SECONDS" "$(ce_result "$i" "$q" 3)" \
            "$(ce_result "$i" "$q" 4)" "$(ce_result "$i" "$q" 5)" \
            "$(awk -v b="$(ce_result "$i" "$q" 6)" -v s="$CE_SECS" 'BEGIN { print b * 8 / s / 1e6 }')" \
            "$(ce_result "$i" "$q" 1)")"
        read -r verb q qa qb < <(_ce_tries "$i" verdict | ce_secant_next "$min" "$max" "$slope" "$q") || return 1
        [ "$verb" = try ] || { pass=${q/none/}; break; }
        if [ -n "$qb" ]; then
            log "        next $CE_QNAME $q: where the line through $CE_QNAME $qa and $qb crosses the limits"
        else
            log "        next $CE_QNAME $q: from $CE_QNAME $qa, at the slope $([ "$i" -eq 0 ] && echo "a block usually has" || echo "the blocks before measured")"
        fi
    done
    CE_Q=$pass
    # A try made before (ce_rescue, ce_reopen) may have lost its encode.
    [ -z "$pass" ] || ce_encode "$i" "$pass" || return 1
    # Only the chosen encode is kept (the results stay: the next block's
    # first step, and a resume, read them).
    local f
    for f in "$CE_DIR/b$i".q*.mkc; do
        [ -e "$f" ] || continue
        [ -n "$pass" ] && [ "$f" = "$CE_DIR/b$i.q$pass.mkc" ] && continue
        rm -f -- "$f"
    done
    printf '%s\n' "${pass:-none}" >"$CE_DIR/b$i.done.tmp" && ce_commit "$CE_DIR/b$i.done.tmp" "$CE_DIR/b$i.done"
}

# ce_rescue I LOSS STRETCH MIN MAX: a second search for block I, which failed
# even at MIN, with looser limits (CE_MAX_LOSS, CE_MAX_STRETCH_LOSS; banding
# stays as it is). Its tries so far are not measured again. Sets
# CE_Q like ce_search; the block is marked (ce_rescued) from the start, so an
# interrupted rescue is taken up again.
ce_rescue() {
    local i=$1 min=$4 max=$5 CE_MAX_LOSS=$2 CE_MAX_STRETCH_LOSS=$3
    : >"$CE_DIR/b$i.rescued.tmp" && ce_commit "$CE_DIR/b$i.rescued.tmp" "$CE_DIR/b$i.rescued" || return 1
    ce_search "$i" "$min" "$min" "$max"
}

# ce_rescued I: block I was searched with the looser limits.
ce_rescued() { [ -e "$CE_DIR/b$1.rescued" ]; }

# ce_chosen I: the quality chosen for block I ("" if not decided, "none" if
# nothing passed).
ce_chosen() { cat -- "$CE_DIR/b$1.done" 2>/dev/null; }

# ---- Samples: short pieces spread over the video, encoded and scored like
# blocks (named s0, s1...), to guess how the whole would go before hours are
# spent on it. They need no shot scan.

# ce_sample_plan DURATION: how many samples a video of DURATION seconds gets;
# 0 when it is too short for at least 3.
ce_sample_plan() {
    awk -v d="$1" -v s="$CE_SAMPLE_SECONDS" -v m="$CE_SAMPLES" \
        'BEGIN { n = int(d / (10 * s)); if (n > m) n = m; print (n < 3 ? 0 : n) }'
}

# ce_sample K N DURATION FPS: makes sample K (from 0) of N the current block,
# as ce_block does: the middle of the K-th of N equal parts.
ce_sample() {
    CE_START="" CE_FPS=$4
    CE_T0=$(awk -v k="$1" -v n="$2" -v d="$3" -v s="$CE_SAMPLE_SECONDS" 'BEGIN { printf "%.3f", d * (k + 0.5) / n - s / 2 }')
    CE_LEN=$(awk -v f="$4" -v s="$CE_SAMPLE_SECONDS" 'BEGIN { l = int(f * s + 0.5); print (l < 1 ? 1 : l) }')
    CE_SECS=$(awk -v l="$CE_LEN" -v f="$4" 'BEGIN { printf "%.3f", l / f }')
    CE_IN=(-ss "$CE_T0" -i "$CE_SRC")
}

# ce_sample_try K Q: sample K (the current block) at quality Q; only the
# numbers are kept (ce_result sK Q FIELD).
ce_sample_try() {
    ce_self "s$1" && ce_try "s$1" "$2" || return 1
    rm -f -- "$CE_DIR/bs$1.q$2.mkc"
}

# ce_stretch_for LOSS: the worst-stretch limit that goes with an average limit
# loosened to LOSS: it grows as much, but to 8 at most (or what it is already):
# more would be plain to see.
ce_stretch_for() {
    awk -v l="$1" -v ml="$CE_MAX_LOSS" -v ms="$CE_MAX_STRETCH_LOSS" \
        'BEGIN { m = ms * l / ml; if (m > 8) m = (ms > 8 ? ms : 8); printf "%.4g\n", m }'
}

# ce_sample_estimate MIN MAX TARGET CAP: reads the tries of samples (or blocks),
# "K Q loss stretch cambi limit bytes seconds" per line, two or more each. Prints "BPS
# LOSS BPS_CAP": the bitrate the video would come to with each at the highest
# quality setting in MIN..MAX that keeps the limits; the average loss limit
# (to 0.1, at most CAP, else "none") with which it would come to TARGET b/s, the
# worst stretch's following it (ce_stretch_for); and the bitrate at CAP.
# As the search does, log(distance from the limits) is taken as a straight line
# in Q; so is log(bytes).
ce_sample_estimate() {
    sort -k1,1n -k2,2n | awk -v min="$1" -v max="$2" -v target="$3" -v cap="$4" -v ml="$CE_MAX_LOSS" -v ms="$CE_MAX_STRETCH_LOSS" -v slope="$CE_SLOPE" '
        function lg(r) { return log(r > 0.01 ? r : 0.01) }
        function dist(j, x,    r, v, m) {
            m = ms * x / ml; if (m > 8) m = (ms > 8 ? ms : 8)
            r = L[j] / x; v = S[j] / m; if (v > r) r = v
            return lg(C[j] > r ? C[j] : r)
        }
        function bps(x,    k, a, b, i, sl, g, q, sb, bits, secs) {
            for (k in first) {
                # The two tries the limits are crossed between, else the
                # lowest and the highest.
                a = first[k]; b = last[k]
                for (i = first[k]; i < last[k]; i++) if (dist(i, x) <= 0 && dist(i + 1, x) > 0) { a = i; b = i + 1 }
                sl = slope; sb = 0
                if (a != b) {
                    sl = (dist(b, x) - dist(a, x)) / (Q[b] - Q[a]); if (sl < 0.01) sl = slope
                    sb = (B[b] - B[a]) / (Q[b] - Q[a]); if (sb > 0) sb = 0
                }
                g = Q[a] - dist(a, x) / sl + 1e-6; q = int(g); if (q > g) q--
                if (q < min) q = min; if (q > max) q = max
                bits += 8 * exp(B[a] + sb * (q - Q[a])); secs += T[a]
            }
            return bits / secs
        }
        { Q[NR] = $2; L[NR] = $3; S[NR] = $4; C[NR] = $5 / $6; B[NR] = log($7); T[NR] = $8
          if (!($1 in first)) first[$1] = NR; last[$1] = NR }
        END {
            if (!NR) exit 1
            need = (bps(ml) <= target ? ml : "none")
            for (t = int(ml * 10) + 1; need == "none" && t / 10 <= cap + 1e-9; t++) if (bps(t / 10) <= target) need = t / 10
            printf "%.0f %s %.0f\n", bps(ml), need, bps(cap > ml ? cap : ml)
        }'
}

# ce_covers SRC DIR: the cover pictures of SRC (image attachments, which
# ffmpeg reads as cover-picture video streams and, copied, would write back as
# video tracks) saved into DIR; sets CE_COVER_ARGS to the ffmpeg output
# arguments that attach them again, with their name and type. The caller
# maps no video stream of SRC but the one it encodes.
ce_covers() {
    local info n_att i=0 idx name mime f
    CE_COVER_ARGS=()
    info=$(ffprobe -v error -show_streams -of json -- "$1") || return 1
    # -attach streams come after the attachments mapped from SRC.
    n_att=$(jq '[.streams[] | select(.codec_type == "attachment")] | length' <<<"$info")
    while IFS=$'\t' read -r idx name mime; do
        [ -n "$idx" ] || continue
        f="$2/cover$i.img"
        quiet ffmpeg -nostdin -v error -y -i "$1" -map "0:$idx" -c copy -frames:v 1 -f image2 "$f" || return 1
        CE_COVER_ARGS+=(-attach "$f" -metadata:s:t:$((n_att + i)) "mimetype=$mime" -metadata:s:t:$((n_att + i)) "filename=$name")
        i=$((i + 1))
    done < <(jq -r '.streams[] | select(.codec_type == "video" and (.disposition.attached_pic // 0) == 1)
        | ((.tags // {}) | with_entries(.key |= ascii_downcase)) as $t
        | [.index, ($t.filename // "cover\(.index).jpg"), ($t.mimetype // "image/jpeg")] | @tsv' <<<"$info")
}

# ce_join OUT [TAG]: the chosen block encodes, in order, as the video of OUT,
# with every other stream, the chapters and metadata copied from the original,
# and TAG, if given, as the MKV_SHRINK global tag.
ce_join() {
    local out=$1 i n q list="$CE_DIR/join.txt" f
    n=$(ce_blocks)
    : >"$list"
    for ((i = 0; i < n; i++)); do
        q=$(ce_chosen "$i")
        f="$CE_DIR/b$i.q$q.mkc"
        [ -s "$f" ] || { log "  block $((i + 1)) has no encode"; return 1; }
        # The concat list reads relative paths from its own folder.
        f=$(realpath -- "$f")
        printf "file '%s'\n" "${f//\'/\'\\\'\'}" >>"$list"
    done
    # The new video takes the old one's language and title. (Mapping its
    # metadata explicitly would stop ffmpeg copying every other stream's, and
    # fonts would lose their MIME type.)
    # -max_interleave_delta 0: the muxer writes strictly in timestamp order.
    # By default it writes whatever has arrived once one stream runs 10 s
    # ahead, and the original's audio and subtitles arrive faster than the
    # joined video: a file came out with the whole episode's audio first and
    # the video after it, which loses audio and subtitles on every seek.
    local lang title
    lang=$(ffprobe -v error -select_streams V:0 -show_entries stream_tags=language -of csv=p=0 -- "$CE_SRC")
    title=$(ffprobe -v error -select_streams V:0 -show_entries stream_tags=title -of csv=p=0 -- "$CE_SRC")
    ce_covers "$CE_SRC" "$CE_DIR" || { log "  could not copy the cover pictures"; return 1; }
    quiet ffmpeg -nostdin -v error -y -f concat -safe 0 -i "$list" -i "$CE_SRC" \
        -map 0:v:0 -map 1 -map -1:v -c copy "${CE_COVER_ARGS[@]}" -map_metadata 1 -map_chapters 1 \
        -metadata:s:v:0 DURATION= ${lang:+-metadata:s:v:0 "language=$lang"} ${title:+-metadata:s:v:0 "title=$title"} \
        ${2:+-metadata "MKV_SHRINK=$2"} "${CE_JOIN_ARGS[@]}" -max_muxing_queue_size 4096 -max_interleave_delta 0 -f matroska "$out"
}
