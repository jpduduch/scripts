#!/usr/bin/env bash
#
# test-hdr.sh - unit tests for lib/hdr.sh.
#
# Usage: bash lib/tests/test-hdr.sh

set -uo pipefail
export LC_ALL=C

HERE=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")
DATA="$HERE/data"
. "$HERE/assert.sh"
. "$HERE/../hdr.sh"

d() { cat -- "$DATA/$1.json"; }

echo "hdr_kind"
assert_eq sdr "$(hdr_kind "$(d vjson-sdr)" "$(d frames-none)")" "sdr"
assert_eq hdr10 "$(hdr_kind "$(d vjson-hdr10)" "$(d frames-hdr10)")" "hdr10"
assert_eq hlg "$(hdr_kind "$(d vjson-hlg)" "$(d frames-none)")" "hlg"
assert_eq dolbyvision "$(hdr_kind "$(d vjson-dv)" "$(d frames-hdr10plus)")" "dolby vision wins over hdr10+"
assert_eq hdr10plus "$(hdr_kind "$(d vjson-hdr10)" "$(d frames-hdr10plus)")" "hdr10+"

echo "hdr_static"
S=$(hdr_static "$(d vjson-hdr10)" "$(d frames-hdr10)")
assert_near 0.68 "$(jq '.master.rx' <<<"$S")" 0.00001 "red x"
assert_near 0.3127 "$(jq '.master.wx' <<<"$S")" 0.00001 "white x"
assert_near 1000 "$(jq '.master.lmax' <<<"$S")" 0.00001 "max luminance"
assert_near 0.005 "$(jq '.master.lmin' <<<"$S")" 0.0000001 "min luminance"
assert_eq 1000 "$(jq '.cll.max_content' <<<"$S")" "max content light"
assert_eq 400 "$(jq '.cll.max_average' <<<"$S")" "max frame-average light"
S_STREAM=$(hdr_static "$(d vjson-hdr10)" "$(d frames-none)")
assert_near 0.68 "$(jq '.master.rx' <<<"$S_STREAM")" 0.00001 "from the stream when the frames have none"
NOSIDE=$(jq -c 'del(.side_data_list)' "$DATA/vjson-hdr10.json")
S_NULL=$(hdr_static "$NOSIDE" "$(d frames-none)")
assert_eq '{"master":null,"cll":null}' "$(jq -c . <<<"$S_NULL")" "no metadata -> nulls"
ZERO_CLL=$(jq -c '.frames[0].side_data_list = [{"side_data_type":"Content light level metadata","max_content":0,"max_average":0}]' "$DATA/frames-none.json")
assert_eq null "$(hdr_static "$NOSIDE" "$ZERO_CLL" | jq -c .cll)" "a CLL of 0,0 means none"

echo "hdr_x265_params"
P=$(hdr_x265_params "$S")
assert_contains "$P" "hdr10=1:hdr10-opt=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:range=limited" "base params"
assert_contains "$P" "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50)" "master-display"
assert_contains "$P" "max-cll=1000,400" "max-cll"
P_NULL=$(hdr_x265_params "$S_NULL")
case $P_NULL in *master-display*|*max-cll*) assert_eq "" "$P_NULL" "no metadata -> no master-display/max-cll" ;;
    *) assert_eq ok ok "no metadata -> no master-display/max-cll" ;; esac

echo "hdr_mkvpropedit_args"
A=$(hdr_mkvpropedit_args "$S")
assert_eq "--edit" "$(sed -n 1p <<<"$A")" "starts with --edit"
assert_eq "track:v1" "$(sed -n 2p <<<"$A")" "the first video track"
assert_contains "$A" "color-transfer-characteristics=16" "transfer PQ"
assert_contains "$A" "color-primaries=9" "primaries BT.2020"
assert_contains "$A" "max-content-light=1000" "max content light"
assert_contains "$A" "max-luminance=1000" "max luminance"
assert_contains "$A" "chromaticity-coordinates-red-x=0.68" "red x"
A_NULL=$(hdr_mkvpropedit_args "$S_NULL")
case $A_NULL in *luminance*|*light*) assert_eq "" "$A_NULL" "no metadata -> colour only" ;;
    *) assert_eq ok ok "no metadata -> colour only" ;; esac

if [ "${1:-}" != --no-ffmpeg ]; then
    echo "hdr_pu21_prep"
    # pu CODE: the luma the PU21 chain gives a flat 10-bit frame of CODE.
    pu() {
        ffmpeg -nostdin -v error -f lavfi -i "nullsrc=s=16x16:d=0.04,format=yuv420p10le,geq=lum=$1:cb=512:cr=512,$(hdr_pu21_prep)" \
            -frames:v 1 -f rawvideo -pix_fmt yuv420p10le - | od -An -tu2 -N2 | tr -d ' '
    }
    assert_eq 0 "$(pu 64)" "code 64 (black) -> 0"
    v=$(pu 509); assert_ok "code 509 (~100 nits) -> 620-630 (got $v)" test "$v" -ge 620 -a "$v" -le 630
    assert_eq 1023 "$(pu 723)" "code 723 (~1000 nits) -> 1023"
    assert_eq 1023 "$(pu 940)" "code 940 (10000 nits) -> 1023"
    a=$(pu 100) b=$(pu 300) c=$(pu 500) e=$(pu 700)
    assert_ok "increasing: $a < $b < $c < $e" test "$a" -lt "$b" -a "$b" -lt "$c" -a "$c" -lt "$e"
    assert_ok "this ffmpeg's CAMBI takes eotf=pq" hdr_cambi_supported
fi

t_done
