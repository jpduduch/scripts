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
