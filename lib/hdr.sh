# hdr.sh - HDR10 helpers for mkv-shrink.sh: detection, static metadata, the
# encoder and mkvpropedit arguments that carry it, and the PU21 filter that
# puts HDR frames on a scale VMAF can measure. Sourced, never executed.
#
# Pure functions: they read ffprobe JSON given as strings and print; nothing
# is changed. Needs jq (and ffmpeg for hdr_probe_frames, hdr_cambi_supported).
# The dynamic-metadata helpers at the end are the exception: they write files.

# The brightest level measured, in nits (cd/m²): HDR10 films are mastered to
# 1000 (some to 4000; above 1000 PU21 is close to flat anyway).
HDR_PEAK=1000

# Colour tags for the NVENC encode (x265 gets them from hdr_x265_params).
HDR_NVENC_ARGS=(-color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -color_range tv)

# hdr_probe_frames SRC: side data of the first 5 frames of the first video
# stream, as JSON (what hdr_kind and hdr_static take as FRAMES_JSON).
hdr_probe_frames() {
    ffprobe -v error -select_streams v:0 -read_intervals %+#5 -show_frames \
        -show_entries frame=side_data_list -of json -- "$1"
}

# hdr_kind VJSON FRAMES_JSON: sdr | hdr10 | hlg | hdr10plus | dolbyvision.
# VJSON is one ffprobe stream object. Dolby Vision and HDR10+ files are also
# HDR10 underneath (their base layer); they are named for what would be lost.
hdr_kind() {
    jq -nr --argjson v "$1" --argjson f "$2" '
        if any($v.side_data_list[]?; .side_data_type == "DOVI configuration record") then "dolbyvision"
        elif any($f.frames[]?.side_data_list[]?; (.side_data_type // "") | contains("SMPTE2094-40")) then "hdr10plus"
        elif $v.color_transfer == "arib-std-b67" then "hlg"
        elif $v.color_transfer == "smpte2084" then "hdr10"
        else "sdr" end'
}

# hdr_static VJSON FRAMES_JSON: the HDR10 static metadata,
#   {"master": {"rx","ry","gx","gy","bx","by","wx","wy","lmax","lmin"} | null,
#    "cll": {"max_content","max_average"} | null}
# chromaticities 0-1, luminances in nits; from the first frame that has it,
# else the stream. A light level of 0,0 (x265 writes one when told none) is
# no light level.
hdr_static() {
    jq -nc --argjson v "$1" --argjson f "$2" '
        def num: if type == "string" then (split("/") | map(tonumber) | if length == 2 then .[0] / .[1] else .[0] end) else . end;
        def find($t): ([$f.frames[]?.side_data_list[]? | select(.side_data_type == $t)][0])
                      // ([$v.side_data_list[]? | select(.side_data_type == $t)][0]);
        (find("Mastering display metadata")) as $m
        | (find("Content light level metadata")) as $c
        | {master: (if $m == null then null else
              {rx: ($m.red_x | num), ry: ($m.red_y | num), gx: ($m.green_x | num), gy: ($m.green_y | num),
               bx: ($m.blue_x | num), by: ($m.blue_y | num), wx: ($m.white_point_x | num), wy: ($m.white_point_y | num),
               lmax: ($m.max_luminance | num), lmin: ($m.min_luminance | num)} end),
           cll: (if $c == null or (($c.max_content // 0) == 0 and ($c.max_average // 0) == 0) then null else
              {max_content: $c.max_content, max_average: $c.max_average} end)}'
}

# hdr_x265_params STATIC_JSON: x265 parameters for an HDR10 encode carrying
# that metadata (without a leading colon).
hdr_x265_params() {
    jq -nr --argjson s "$1" '
        def c: . * 50000 | round | tostring;
        def l: . * 10000 | round | tostring;
        "hdr10=1:hdr10-opt=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:range=limited"
        + (if $s.master then ($s.master | ":master-display=G(\(.gx | c),\(.gy | c))B(\(.bx | c),\(.by | c))R(\(.rx | c),\(.ry | c))WP(\(.wx | c),\(.wy | c))L(\(.lmax | l),\(.lmin | l))") else "" end)
        + (if $s.cll then ":max-cll=\($s.cll.max_content),\($s.cll.max_average)" else "" end)'
}

# hdr_mkvpropedit_args STATIC_JSON: mkvpropedit arguments, one a line, that
# write the HDR10 colour description and that metadata on the first video
# track. Codes from ISO/IEC 23091-2: primaries 9 BT.2020, transfer 16 PQ,
# matrix 9 BT.2020 non-constant; Matroska range 1 is broadcast (limited).
hdr_mkvpropedit_args() {
    jq -nr --argjson s "$1" '
        ["--edit", "track:v1",
         "--set", "color-primaries=9", "--set", "color-transfer-characteristics=16",
         "--set", "color-matrix-coefficients=9", "--set", "color-range=1"]
        + (if $s.master then ($s.master |
            ["--set", "chromaticity-coordinates-red-x=\(.rx)", "--set", "chromaticity-coordinates-red-y=\(.ry)",
             "--set", "chromaticity-coordinates-green-x=\(.gx)", "--set", "chromaticity-coordinates-green-y=\(.gy)",
             "--set", "chromaticity-coordinates-blue-x=\(.bx)", "--set", "chromaticity-coordinates-blue-y=\(.by)",
             "--set", "white-coordinates-x=\(.wx)", "--set", "white-coordinates-y=\(.wy)",
             "--set", "max-luminance=\(.lmax)", "--set", "min-luminance=\(.lmin)"]) else [] end)
        + (if $s.cll then ["--set", "max-content-light=\($s.cll.max_content)", "--set", "max-frame-light=\($s.cll.max_average)"] else [] end)
        | .[]'
}

# hdr_pu21_prep: the filter chain that turns a 10-bit PQ frame into what
# VMAF measures for HDR. Each luma code is decoded to light (PQ, SMPTE ST
# 2084), clamped to 0.005-HDR_PEAK nits, and encoded with PU21 (Mantiuk &
# Azimi 2021, "banding_glare" parameters): a scale on which equal steps are
# about equally visible, as VMAF expects of SDR code values. The result is
# spread over the full 10-bit range (HDR_PEAK -> 1023). Chroma is set flat:
# VMAF measures luma only.
# PU21 parameters: github.com/gfxdisp/pu21, matlab/pu21_encoder.m, type
# banding_glare ("parameters were updated on 06/02/2020"; checked 2026-12-15).
hdr_pu21_prep() {
    local m1=0.1593017578125 m2=78.84375 c1=0.8359375 c2=18.8515625 c3=18.6875
    local p1=0.353487901 p2=0.3734658629 p3=8.277049286e-05 p4=0.9062562627
    local p5=0.09150303166 p6=0.9099517204 p7=596.3148142
    local peak_pu
    peak_pu=$(awk -v L="$HDR_PEAK" -v p1=$p1 -v p2=$p2 -v p3=$p3 -v p4=$p4 -v p5=$p5 -v p6=$p6 -v p7=$p7 \
        'BEGIN { printf "%.10g", p7 * (((p1 + p2 * L ^ p4) / (1 + p3 * L ^ p4)) ^ p5 - p6) }')
    # st(0) PQ signal ^ (1/m2); st(1) light in nits; st(2) L ^ p4.
    printf "format=yuv420p10le,lutyuv=y='%s':u=512:v=512" \
        "st(0,pow(clip((val-64)/876,0,1),1/$m2));st(1,clip(10000*pow(max(ld(0)-$c1,0)/($c2-$c3*ld(0)),1/$m1),0.005,$HDR_PEAK));st(2,pow(ld(1),$p4));clip(round(1023*$p7*(pow(($p1+$p2*ld(2))/(1+$p3*ld(2)),$p5)-$p6)/$peak_pu),0,1023)"
}

# hdr_cambi_supported [FFMPEG]: 0 when FFMPEG's (default: the one in PATH)
# libvmaf measures banding with the PQ curve (CAMBI's eotf=pq option, libvmaf 3.0+).
hdr_cambi_supported() {
    # (CAMBI refuses frames much smaller than this.)
    "${1:-ffmpeg}" -nostdin -v error -f lavfi -i color=gray:s=320x240:d=0.04,format=yuv420p10le \
        -f lavfi -i color=gray:s=320x240:d=0.04,format=yuv420p10le \
        -lavfi "[0:v][1:v]libvmaf=feature='name=cambi\\:eotf=pq'" -f null - >/dev/null 2>&1
}

# ------------------------------------------------------- dynamic metadata
# Dolby Vision (an RPU per frame) and HDR10+ (SMPTE ST 2094-40, an SEI per
# frame) ride inside the HEVC stream, so an encode loses them. These carry
# them over: taken from the source once, put into the encoded stream, which
# is then remuxed with everything else. They need dovi_tool and
# hdr10plus_tool (github.com/quietvoid), and mkvtoolnix.

# hdr_dv_record VJSON: "PROFILE COMPAT EL" from the stream's Dolby Vision
# configuration record (EL 1: an enhancement layer, profile 7); nothing
# when there is none.
hdr_dv_record() {
    jq -r '[.side_data_list[]? | select(.side_data_type == "DOVI configuration record")][0] // empty
        | "\(.dv_profile) \(.dv_bl_signal_compatibility_id) \(.el_present_flag // 0)"' <<<"$1"
}

# hdr_has_hdr10plus FRAMES_JSON: 0 when the probed frames carry HDR10+.
hdr_has_hdr10plus() {
    jq -e 'any(.frames[]?.side_data_list[]?; (.side_data_type // "") | contains("SMPTE2094-40"))' <<<"$1" >/dev/null
}

# _hdr_annexb SRC: the first video stream as raw (Annex B) HEVC, on stdout.
_hdr_annexb() { ffmpeg -nostdin -v error -i "$1" -map 0:v:0 -c copy -bsf:v hevc_mp4toannexb -f hevc -; }

# hdr_dv_extract SRC OUT [convert]: every frame's RPU into OUT. With
# convert, a profile 7 RPU is made 8.1 (dovi_tool mode 2), for a re-encoded
# base without its enhancement layer.
hdr_dv_extract() {
    local -a mode=()
    [ "${3:-}" = convert ] && mode=(-m 2)
    _hdr_annexb "$1" 2>/dev/null | dovi_tool "${mode[@]}" extract-rpu - -o "$2" >/dev/null 2>&1
    local s=("${PIPESTATUS[@]}")
    [ "${s[0]}" = 0 ] && [ "${s[1]}" = 0 ] && [ -s "$2" ]
}

# hdr_dv_count RPU: how many frames the RPU file covers.
hdr_dv_count() { dovi_tool info -s -i "$1" 2>/dev/null | awk '$1 == "Frames:" { print $2; exit }'; }

# hdr_hdr10plus_extract SRC OUT: every frame's HDR10+ metadata into OUT (JSON).
hdr_hdr10plus_extract() {
    _hdr_annexb "$1" 2>/dev/null | hdr10plus_tool extract - -o "$2" >/dev/null 2>&1
    local s=("${PIPESTATUS[@]}")
    [ "${s[0]}" = 0 ] && [ "${s[1]}" = 0 ] && [ -s "$2" ]
}

# hdr_hdr10plus_count JSON: how many frames the HDR10+ metadata covers.
hdr_hdr10plus_count() { jq '.SceneInfo | length' -- "$1" 2>/dev/null; }

# hdr_dv_from_hdr10plus JSON STATIC_JSON OUT: a Dolby Vision 8.1 RPU made
# from HDR10+ metadata: its scene brightness becomes the per-shot L1, the
# static metadata L6. A real Dolby Vision grade also has trims (L2/L8);
# HDR10+ has none to give.
hdr_dv_from_hdr10plus() {
    local cfg="$3.json"
    jq -n --argjson s "$2" '{cm_version: "V40", profile: "8.1",
        level6: {max_display_mastering_luminance: (($s.master.lmax // 1000) | round),
                 min_display_mastering_luminance: ((($s.master.lmin // 0.005) * 10000) | round),
                 max_content_light_level: ($s.cll.max_content // 0),
                 max_frame_average_light_level: ($s.cll.max_average // 0)}}' >"$cfg" &&
        dovi_tool generate -j "$cfg" --hdr10plus-json "$1" -o "$3" >/dev/null 2>&1
    local rc=$?
    rm -f -- "$cfg"
    [ "$rc" = 0 ] && [ -s "$3" ]
}

# hdr_dynamic_inject MKV OUT RPU JSON: OUT is MKV with the RPU and/or the
# HDR10+ JSON (either may be empty) put into its video stream. Everything
# else (tracks, attachments, chapters, tags, the video track's name,
# language, flags and timestamps) stays as in MKV. Work files go beside OUT.
# mkvmerge makes the track's default duration up from the rounded
# timestamps (42 ms for 23.976 fps), so MKV's is set back; its HDR10 track
# values are not carried either: the caller writes them after.
hdr_dynamic_inject() {
    local mkv=$1 out=$2 rpu=$3 json=$4 a="$2.a.hevc" b="$2.b.hevc" ts="$2.ts" v
    v=$(mkvmerge -J "$mkv" | jq -c '[.tracks[] | select(.type == "video")][0]') && [ "$v" != null ] || return 1
    _hdr_annexb "$mkv" >"$a" || { rm -f -- "$a"; return 1; }
    if [ -n "$json" ]; then
        hdr10plus_tool inject -i "$a" -j "$json" -o "$b" >/dev/null 2>&1 && mv -- "$b" "$a" ||
            { rm -f -- "$a" "$b"; return 1; }
    fi
    if [ -n "$rpu" ]; then
        dovi_tool inject-rpu -i "$a" --rpu-in "$rpu" -o "$b" >/dev/null 2>&1 && mv -- "$b" "$a" ||
            { rm -f -- "$a" "$b"; return 1; }
    fi
    mkvextract "$mkv" timestamps_v2 "$(jq -r .id <<<"$v"):$ts" >/dev/null 2>&1 || { rm -f -- "$a" "$ts"; return 1; }
    local -a args
    mapfile -t args < <(jq -r '.properties | ["--language", "0:\(.language_ietf // .language // "und")"]
        + (if .track_name then ["--track-name", "0:\(.track_name)"] else [] end)
        + ["--default-track-flag", "0:\(if .default_track then "yes" else "no" end)",
           "--forced-display-flag", "0:\(if .forced_track then "yes" else "no" end)"] | .[]' <<<"$v")
    mkvmerge -q -o "$out" --timestamps "0:$ts" "${args[@]}" "$a" --no-video "$mkv" >/dev/null 2>&1
    local rc=$?
    rm -f -- "$a" "$ts"
    # mkvmerge: 1 is warnings only.
    [ "$rc" -le 1 ] || { rm -f -- "$out"; return 1; }
    local dd
    dd=$(jq -r '.properties.default_duration // empty' <<<"$v")
    [ -z "$dd" ] || mkvpropedit --quiet "$out" --edit track:v1 --set "default-duration=$dd" >/dev/null 2>&1 ||
        { rm -f -- "$out"; return 1; }
}
