# fixtures.sh - builds the synthetic test videos. Sourced.
# Each function writes into DIR (made if needed) and prints the file's path;
# an existing file is reused.

# ffmpeg 8 takes colour properties from the frames: -color_trc and the like
# on the output would be ignored.
_FX_HDR_PARAMS=setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc:range=tv

_fx_ff() { ffmpeg -nostdin -hide_banner -loglevel error -y "$@"; }

# fx_sdr DIR: sdr.mkv, 640x360 H.264, 24 fps, 20 s, with an AAC track.
fx_sdr() {
    local out="$1/sdr.mkv"
    mkdir -p -- "$1"
    [ -s "$out" ] || _fx_ff -f lavfi -i testsrc2=s=640x360:r=24:d=20 -f lavfi -i sine=r=48000:d=20 \
        -c:v libx264 -crf 4 -pix_fmt yuv420p -c:a aac -shortest "$out" || return 1
    printf '%s\n' "$out"
}

# fx_hdr10 DIR [nomaster]: hdr10.mkv (or hdr10-nomaster.mkv), 1280x720 10-bit
# HEVC tagged HDR10 (BT.2020, PQ), 24 fps, 10 s, with an AAC track; mastering
# display and MaxCLL/MaxFALL unless nomaster.
fx_hdr10() {
    local name=hdr10 x265="hdr10=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc"
    if [ "${2:-}" = nomaster ]; then
        name=hdr10-nomaster
    else
        x265+=":master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50):max-cll=1000,400"
    fi
    local out="$1/$name.mkv"
    mkdir -p -- "$1"
    [ -s "$out" ] || _fx_ff -f lavfi -i testsrc2=s=1280x720:r=24:d=10 -f lavfi -i sine=r=48000:d=10 \
        -vf "$_FX_HDR_PARAMS" -c:v libx265 -pix_fmt yuv420p10le -crf 4 -x265-params "log-level=error:$x265" \
        -c:a aac -shortest "$out" || return 1
    printf '%s\n' "$out"
}

# fx_hdr_ffv1 DIR: hdr-ffv1.mkv, 2 s of 320x180 10-bit FFV1 tagged HDR10
# (an HDR file that is not HEVC).
fx_hdr_ffv1() {
    local out="$1/hdr-ffv1.mkv"
    mkdir -p -- "$1"
    [ -s "$out" ] || _fx_ff -f lavfi -i testsrc2=s=320x180:r=24:d=2 -vf "$_FX_HDR_PARAMS" \
        -c:v ffv1 -pix_fmt yuv420p10le "$out" || return 1
    printf '%s\n' "$out"
}

# fx_cover DIR: cover.mkv, sdr.mkv with a JPEG poster attachment (which
# ffmpeg reads as a cover-picture video stream).
fx_cover() {
    local out="$1/cover.mkv"
    mkdir -p -- "$1"
    if [ ! -s "$out" ]; then
        fx_sdr "$1" >/dev/null || return 1
        _fx_ff -f lavfi -i testsrc2=s=300x450:d=0.04 -frames:v 1 "$1/poster.jpg" &&
            mkvmerge -q -o "$out" "$1/sdr.mkv" --attachment-name poster \
                --attachment-mime-type image/jpeg --attach-file "$1/poster.jpg" || return 1
    fi
    printf '%s\n' "$out"
}

# _fx_hdr10plus_json N OUT: HDR10+ metadata for N frames, two scenes, in the
# JSON form hdr10plus_tool reads and writes.
_fx_hdr10plus_json() {
    jq -n --argjson n "$1" '
        def frame($i; $scene; $first; $avg; $max):
            {LuminanceParameters: {AverageRGB: $avg,
                LuminanceDistributions: {DistributionIndex: [1, 5, 10, 25, 50, 75, 90, 95, 99],
                    DistributionValues: [10, 100, 200, 400, $avg, 2000, 4000, 6000, $max]},
                MaxScl: [$max, $max, $max]},
             NumberOfWindows: 1, TargetedSystemDisplayMaximumLuminance: 0,
             SceneFrameIndex: ($i - $first), SceneId: $scene, SequenceFrameIndex: $i};
        ($n / 2 | floor) as $h
        | {JSONInfo: {HDR10plusProfile: "A", Version: "1.0"}, ToolInfo: {Tool: "mkv-shrink tests", Version: "1"},
           SceneInfo: [range(0; $n) as $i
               | if $i < $h then frame($i; 0; 0; 1000; 20000) else frame($i; 1; $h; 3000; 60000) end],
           SceneInfoSummary: {SceneFirstFrameIndex: [0, $h], SceneFrameNumbers: [$h, $n - $h]}}' >"$2"
}

# _fx_dynamic DIR NAME WHAT: NAME.mkv, the hdr10 fixture with dynamic
# metadata put in its video stream: WHAT is dv (a generated Dolby Vision 8.1
# RPU, two shots), hdr10plus, or both. Needs dovi_tool / hdr10plus_tool.
_fx_dynamic() {
    local out="$1/$2.mkv" w="$1/$2.work" n
    mkdir -p -- "$1"
    if [ ! -s "$out" ]; then
        fx_hdr10 "$1" >/dev/null || return 1
        rm -rf -- "$w"; mkdir -p -- "$w"
        n=$(ffprobe -v error -count_packets -select_streams v:0 -show_entries stream=nb_read_packets -of csv=p=0 -- "$1/hdr10.mkv")
        _fx_ff -i "$1/hdr10.mkv" -map 0:v:0 -c copy -bsf:v hevc_mp4toannexb -f hevc "$w/v.hevc" || return 1
        if [ "$3" != dv ]; then
            _fx_hdr10plus_json "$n" "$w/hdr10plus.json" &&
                hdr10plus_tool inject -i "$w/v.hevc" -j "$w/hdr10plus.json" -o "$w/p.hevc" >/dev/null &&
                mv -- "$w/p.hevc" "$w/v.hevc" || return 1
        fi
        if [ "$3" != hdr10plus ]; then
            jq -n --argjson n "$n" '{cm_version: "V40", profile: "8.1", length: $n,
                level6: {max_display_mastering_luminance: 1000, min_display_mastering_luminance: 50,
                         max_content_light_level: 1000, max_frame_average_light_level: 400},
                shots: [{start: 0, duration: ($n / 2 | floor), metadata_blocks: [{Level1: {min_pq: 0, max_pq: 2828, avg_pq: 1229}}]},
                        {start: ($n / 2 | floor), duration: ($n - ($n / 2 | floor)), metadata_blocks: [{Level1: {min_pq: 0, max_pq: 3079, avg_pq: 1800}}]}]}' >"$w/gen.json" &&
                dovi_tool generate -j "$w/gen.json" -o "$w/rpu.bin" >/dev/null &&
                dovi_tool inject-rpu -i "$w/v.hevc" --rpu-in "$w/rpu.bin" -o "$w/d.hevc" >/dev/null &&
                mv -- "$w/d.hevc" "$w/v.hevc" || return 1
        fi
        mkvmerge -q -o "$out" --default-duration 0:24p "$w/v.hevc" --no-video "$1/hdr10.mkv" || return 1
        rm -rf -- "$w"
    fi
    printf '%s\n' "$out"
}

# fx_dv81 DIR, fx_hdr10plus DIR, fx_dv_hdr10plus DIR: the hdr10 fixture as
# Dolby Vision 8.1, as HDR10+, and with both.
fx_dv81() { _fx_dynamic "$1" dv81 dv; }
fx_hdr10plus() { _fx_dynamic "$1" hdr10plus hdr10plus; }
fx_dv_hdr10plus() { _fx_dynamic "$1" dv-hdr10plus both; }
