#!/usr/bin/env bash
#
# copy-videos.sh - copies every video file on the removable drives (USB hard
# drives, flash drives, memory cards, optical discs) into ~/Videos.
# Linux (UDisks); Fedora/GNOME.
#
#   1. The drives are mounted first with usb-mount.sh, which also powers
#      back on a drive it powered off earlier (--no-mount uses only what is
#      already mounted). When every drive is already mounted (GNOME's
#      automount got there first), this step is skipped. Folders given on
#      the command line are searched
#      instead of the drives.
#   2. Videos are found by extension (mkv, mp4, avi, mov, m2ts, vob, ...),
#      in every folder except hidden ones, the recycle bins and "System
#      Volume Information". A .ts file counts only when it really is an MPEG
#      transport stream, not TypeScript source.
#   3. Every video lands directly in ~/Videos under its own file name; no
#      folders are made there, whatever folder it sat in on the drive:
#      E:\Trips\2024\beach.mp4 lands in ~/Videos/beach.mp4.
#   4. Nothing is overwritten. A file already there with the same size was
#      copied before and is skipped, so running again copies only what is
#      new; a different file with the same name gets " (2)" added. The free
#      space is checked before the first byte is copied.
#   5. Each file is copied with cp straight under its final name, so a
#      player (Kodi) can start on it while it is still copying. A copy that
#      fails or is stopped (Ctrl+C) is deleted; one cut short by a crash or
#      power loss is noted in DEST/.copy-videos-partial, deleted on the next
#      run and copied again.
#      --off powers the drives off afterwards, when every copy worked.
#   6. Videos split into zip volumes by bd-split.sh (NAME.zip.001, .002,
#      ..., one per disc) are collected in DEST/temp, disc by disc, and once
#      every volume is there the video is extracted into DEST and the
#      volumes are deleted; until then it says which volume is still
#      missing. Only video sets are collected: a .001 whose zip holds a
#      video, and the later volumes of a set already started (in DEST/temp
#      or in this run), so insert the discs in order. DEST/temp is where
#      usb-autorun collects too, so the two can share a set.
#
# Usage: copy-videos.sh [options] [FOLDER...]     (see --help)

set -euo pipefail
export LC_ALL=C.UTF-8

HERE=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
# shellcheck source=lib/removable.sh
source "$HERE/lib/removable.sh"

VIDEO_EXT=(3g2 3gp asf avi divx f4v flv m2t m2ts m2v m4v mkv mov mp4 mpe mpeg
           mpg mts mxf ogm ogv qt rm rmvb ts vob webm wmv wtv)

DEST=""
DRY_RUN=0
MOUNT=1
POWER_OFF=0
FOLDERS=()

SRC_DIRS=()     # where to look
PLAN_SRC=()
PLAN_DST=()
PLAN_SIZE=()
SKIPPED=0
TEMP_DIR=""     # DEST/temp: zip volumes collect here (as with usb-autorun)
PARTS=0         # zip volumes in the plan
PARTIAL=""      # the file being copied, deleted if the copy fails
MARKER=""       # notes PARTIAL on disk, for a run that dies outright
LEFTOVER=""     # dry run: the half-copied file a real run would delete

log() { printf '[copy-videos] %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
human() { awk -v b="$1" 'BEGIN { split("B KiB MiB GiB TiB", u); i = 1
          while (b >= 1024 && i < 5) { b /= 1024; i++ } printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i] }'; }

usage() {
    cat <<'EOF'
Usage: copy-videos.sh [options] [FOLDER...]

Copies every video on the removable drives (USB disks, flash drives, memory
cards, optical discs) straight into ~/Videos, without subfolders. Nothing
is overwritten: a different video with a name already taken gets " (2)",
and what was copied before is skipped.

A video split across discs by bd-split.sh (NAME.zip.001, .002, ...) is
collected in ~/Videos/temp one disc at a time, then joined back into
~/Videos once the last volume has arrived (needs 7z). Insert the discs in
order: a later volume is only taken once its set has started.

  FOLDER        search these folders instead of the removable drives
  -d, --dest DIR   where to copy to (default: ~/Videos)
  -n, --dry-run    list what would be copied, copy nothing
  --no-mount       do not mount drives first; use only the ones mounted
  --off            unmount and power off the drives when everything copied
  -h, --help       this help
EOF
}

parse_args() {
    while (($#)); do
        case $1 in
            -d|--dest) [[ $# -ge 2 ]] || die "$1 needs a folder"; DEST=$2; shift ;;
            -n|--dry-run) DRY_RUN=1 ;;
            --no-mount) MOUNT=0 ;;
            --off) POWER_OFF=1 ;;
            -h|--help) usage; exit 0 ;;
            -*) usage >&2; die "Unknown option: $1" ;;
            *) [[ -d $1 ]] || die "Not a folder: $1"; FOLDERS+=("$1") ;;
        esac
        shift
    done
    if [[ -z $DEST ]]; then
        DEST=$(xdg-user-dir VIDEOS 2>/dev/null || true)
        [[ -n $DEST && $DEST != "$HOME" ]] || DEST=$HOME/Videos
    fi
    DEST=$(realpath -m -- "$DEST")
}

# True when there is nothing for usb-mount.sh to do: some removable drive is
# mounted, every filesystem on the drives is mounted (or unlocked, for an
# encrypted one), and no drive is waiting to be powered back on.
all_mounted() {
    local disk dev fs any=0
    local ports=${XDG_STATE_HOME:-$HOME/.local/state}/usb-mount/powered-off-ports
    [[ -s $ports ]] && return 1
    while IFS= read -r disk; do
        while IFS=$'\t' read -r dev fs; do
            case $fs in
                crypto_LUKS|BitLocker)
                    lsblk -nrpo TYPE -- "$dev" | grep -qx crypt || return 1 ;;
                *)
                    [[ -n $(rm_mountpoint "$dev") ]] || return 1
                    any=1 ;;
            esac
        done < <(rm_volumes "$disk")
    done < <(rm_disks)
    ((any))
}

find_sources() {
    local f disk dev fs mp
    if ((${#FOLDERS[@]})); then
        for f in "${FOLDERS[@]}"; do
            SRC_DIRS+=("$(realpath -- "$f")")
        done
        return 0
    fi
    if ((MOUNT)) && all_mounted; then
        log "The drives are already mounted; going straight to copying."
    elif ((MOUNT)); then
        # Mount errors are reported there; carry on with whatever mounted.
        "$HERE/usb-mount.sh" || log "Some drives could not be mounted; copying from the others."
    fi
    while IFS= read -r disk; do
        while IFS=$'\t' read -r dev fs; do
            mp=$(rm_mountpoint "$dev")
            [[ -n $mp && -d $mp ]] || continue
            SRC_DIRS+=("$mp")
        done < <(rm_volumes "$disk")
    done < <(rm_disks)
    ((${#SRC_DIRS[@]})) || die "No mounted removable drives found. Plug one in (or check usb-mount.sh --list)."
}

# True when a .ts file starts like an MPEG transport stream (0x47 sync byte
# every 188 bytes), and not like TypeScript.
is_mpeg_ts() {
    local a b
    a=$(od -An -tx1 -N1 -- "$1" 2>/dev/null | tr -d ' \n')
    b=$(od -An -tx1 -j188 -N1 -- "$1" 2>/dev/null | tr -d ' \n')
    [[ $a == 47 && $b == 47 ]]
}

# free_name DST SIZE: DST, or DST with " (2)", " (3)"... before the
# extension when that name is taken (or about to be, by an earlier file of
# this run). Fails when one of those names already holds a file of SIZE
# bytes, or is about to: this video was copied on an earlier run, or is
# also on another drive or in another folder and copied once already.
free_name() {
    local dst=$1 size=$2 stem ext n=2 cand j taken
    stem=${dst%.*}; ext=${dst##*.}
    cand=$dst
    while :; do
        taken=0
        if [[ $cand != "$LEFTOVER" ]]; then
            [[ -f $cand && $(stat -c %s -- "$cand") == "$size" ]] && return 1
            [[ -e $cand ]] && taken=1
        fi
        for j in "${!PLAN_DST[@]}"; do
            [[ ${PLAN_DST[j]} == "$cand" ]] || continue
            [[ ${PLAN_SIZE[j]} == "$size" ]] && return 1
            taken=1
        done
        ((taken)) || break
        cand="$stem ($n).$ext"; n=$((n + 1))
    done
    printf '%s' "$cand"
}

# ------------------------------------------------------------ zip volumes

# Prints the set (name.zip, lower case) a 7-Zip split volume NAME.zip.NNN
# belongs to; fails for any other name. Lower case because a disc may
# record names in upper case.
part_set() {
    local lower=${1,,}
    [[ $lower =~ ^(.+\.zip)\.[0-9]{3,}$ ]] || return 1
    printf '%s\n' "${BASH_REMATCH[1]}"
}

part_number() { [[ ${1,,} =~ \.zip\.([0-9]{3,})$ ]] && echo $((10#${BASH_REMATCH[1]})); }

is_video_name() {
    local e lower=${1,,}
    for e in "${VIDEO_EXT[@]}"; do [[ $lower == *."$e" ]] && return 0; done
    return 1
}

# True when the zip that starts in FILE (a .001 volume) holds a video
# first: its local header (PK 03 04) gives the name at byte 30.
zip_holds_video() {
    local len
    [[ $(od -An -tx1 -N4 -- "$1" | tr -d ' \n') == 504b0304 ]] || return 1
    len=$(od -An --endian=little -tu2 -j26 -N2 -- "$1" | tr -d ' ')
    is_video_name "$(dd if="$1" bs=1 skip=30 count="$len" status=none)"
}

# True when DEST/temp already holds a volume of SET.
collecting() {
    local f
    [[ -d $TEMP_DIR ]] || return 1
    for f in "$TEMP_DIR"/*; do
        [[ -f $f && $(part_set "${f##*/}") == "$1" ]] && return 0
    done
    return 1
}

# Writes the last BYTES of the concatenated FILES.
tail_of_parts() {
    local bytes=$1 total=0 i
    shift
    local -a needed=()
    for ((i = $#; i >= 1 && total < bytes; i--)); do
        needed=("${!i}" "${needed[@]}")
        total=$((total + $(stat -c %s -- "${!i}")))
    done
    {
        tail -c "$bytes" -- "${needed[0]}"
        ((${#needed[@]} == 1)) || cat -- "${needed[@]:1}"
    } | tail -c "$bytes"
}

# True when the concatenated FILES end with a zip's end-of-central-directory
# record (PK 05 06, 22 bytes plus a comment that ends the file): the last
# volume of the set is there.
zip_ends() {
    local tail size off
    tail=$(mktemp)
    tail_of_parts 65557 "$@" >"$tail"
    size=$(stat -c %s -- "$tail")
    for off in $(grep -obaP 'PK\x05\x06' "$tail" | cut -d: -f1 | sort -rn); do
        ((off + 22 <= size)) || continue
        if ((off + 22 + $(od -An --endian=little -tu2 -j $((off + 20)) -N2 -- "$tail" | tr -d ' ') == size)); then
            rm -f -- "$tail"
            return 0
        fi
    done
    rm -f -- "$tail"
    return 1
}

# Joins back every set in DEST/temp whose volumes have all arrived:
# extracts it into DEST (nothing overwritten) and deletes its volumes.
# Reports the ones still waiting for a disc. Fails if an extraction did.
finish_sets() {
    local f set n stage entry name dst size need avail bad=0
    local -A seen=()
    local -a vols=()
    [[ -d $TEMP_DIR ]] || return 0
    for f in "$TEMP_DIR"/*; do
        [[ -f $f ]] || continue
        set=$(part_set "${f##*/}") || continue
        [[ -z ${seen[$set]-} ]] || continue
        seen[$set]=1
        # The volumes in order, 1 to N with no gap.
        local -A byn=()
        for entry in "$TEMP_DIR"/*; do
            [[ -f $entry && $(part_set "${entry##*/}") == "$set" ]] || continue
            byn[$(part_number "${entry##*/}")]=$entry
        done
        vols=()
        for ((n = 1; n <= ${#byn[@]}; n++)); do
            [[ -n ${byn[$n]-} ]] || break
            vols+=("${byn[$n]}")
        done
        unset byn
        if ((${#vols[@]} == 0)); then
            name=${f##*/}
            log "${name%.*.*} is waiting for its first disc (${name%.*}.001)."
            continue
        fi
        # Shown as the discs spell it: Movie, not movie.
        name=${vols[0]##*/}
        set=${name%.*}
        if ! zip_ends "${vols[@]}"; then
            log "${set%.*}: ${#vols[@]} volume(s) in $TEMP_DIR; insert the disc with $(printf '%s.%03d' "$set" $(( ${#vols[@]} + 1 )))."
            continue
        fi
        command -v 7z >/dev/null ||
            { log "${set%.zip}: every volume is here, but 7z is missing (sudo dnf install 7zip)."; bad=1; continue; }
        need=0
        for entry in "${vols[@]}"; do need=$((need + $(stat -c %s -- "$entry"))); done
        avail=$(free_space)
        if ((need >= avail)); then
            log "${set%.zip}: not enough space to join it ($(human "$need") needed, $(human "$avail") free); the volumes are kept."
            bad=1
            continue
        fi
        log "Joining ${set%.zip} from ${#vols[@]} volumes..."
        stage=$(mktemp -d "$DEST/.copy-videos-join.XXXXXX")
        if ! 7z x -y -bso0 -bsp0 -o"$stage" -- "${vols[0]}" >&2; then
            rm -rf -- "$stage"
            log "${set%.zip}: the volumes do not extract (a bad copy?); they are kept in $TEMP_DIR."
            bad=1
            continue
        fi
        while IFS= read -r -d '' entry; do
            name=${entry##*/}
            if [[ -f $entry && ! -L $entry ]]; then
                size=$(stat -c %s -- "$entry")
                if ! dst=$(free_name "$DEST/$name" "$size"); then
                    log "Already in $DEST: $name"
                    continue
                fi
                mv -n -- "$entry" "$dst" && chmod 644 -- "$dst" && log "Joined into $dst"
            elif [[ -d $entry && ! -L $entry && ! -e $DEST/$name ]]; then
                mv -n -- "$entry" "$DEST/" && log "Joined into $DEST/$name/"
            else
                log "Left out of ${set%.zip}: $name (a name already in $DEST, or not a file)."
            fi
        done < <(find "$stage" -mindepth 1 -maxdepth 1 -print0)
        rm -rf -- "$stage"
        rm -f -- "${vols[@]}"
    done
    rmdir -- "$TEMP_DIR" 2>/dev/null || true
    ((bad == 0))
}

# Adds a zip volume FILE to the plan, to be collected in DEST/temp, when it
# belongs to a video set (see the header). Prints nothing; counts PARTS.
plan_part() {
    local file=$1 size=$2 name=${1##*/} set n dst j
    set=$(part_set "$name")
    n=$(part_number "$name")
    if ((n == 1)); then
        zip_holds_video "$file" || return 0
        STARTED[$set]=1
    elif [[ -z ${STARTED[$set]-} ]] && ! collecting "$set"; then
        log "Skipped $file: no earlier volume of it is in $TEMP_DIR. Insert the disc with ${name%.*}.001 first (or ignore this if it was joined already)."
        return 0
    fi
    dst=$TEMP_DIR/$name
    if [[ -f $dst && $dst != "$LEFTOVER" ]]; then
        if [[ $(stat -c %s -- "$dst") == "$size" ]]; then
            SKIPPED=$((SKIPPED + 1))
        else
            log "Skipped $file: a different $name is already in $TEMP_DIR."
        fi
        return 0
    fi
    for j in "${!PLAN_DST[@]}"; do
        [[ ${PLAN_DST[j]} != "$dst" ]] || return 0
    done
    PLAN_SRC+=("$file"); PLAN_DST+=("$dst"); PLAN_SIZE+=("$size")
    PARTS=$((PARTS + 1))
}

plan() {
    local i dir file dst size args=() e
    local -A STARTED=()
    for e in "${VIDEO_EXT[@]}"; do args+=(-o -iname "*.$e"); done
    args+=(-o -iregex '.*\.zip\.[0-9][0-9][0-9]+')
    args=("${args[@]:1}")

    for i in "${!SRC_DIRS[@]}"; do
        dir=${SRC_DIRS[i]}
        log "Looking for videos in $dir..."
        while IFS= read -r -d '' file; do
            [[ ${file,,} == *.ts ]] && ! is_mpeg_ts "$file" && continue
            size=$(stat -c %s -- "$file")
            if part_set "${file##*/}" >/dev/null; then
                plan_part "$file" "$size"
                continue
            fi
            if ! dst=$(free_name "$DEST/${file##*/}" "$size"); then
                SKIPPED=$((SKIPPED + 1))
                continue
            fi
            PLAN_SRC+=("$file"); PLAN_DST+=("$dst"); PLAN_SIZE+=("$size")
        done < <(find "$dir" -mindepth 1 \
                    \( -name '.*' -o -iname '$RECYCLE.BIN' -o -iname 'RECYCLER' \
                       -o -iname 'System Volume Information' -o -name 'lost+found' \
                       -o -path "$DEST" \) -prune \
                    -o -type f \( "${args[@]}" \) -print0 2>/dev/null | sort -z)
    done
}

# The free bytes where DEST is (or will be).
free_space() {
    local d=$DEST
    while [[ ! -d $d ]]; do d=$(dirname -- "$d"); done
    df -B1 --output=avail -- "$d" | tail -1 | tr -d ' '
}

copy_one() {
    local src=$1 dst=$2
    mkdir -p -- "$(dirname -- "$dst")"
    # Claim the name first: never write over a file that appeared meanwhile.
    ( set -C; : >"$dst" ) 2>/dev/null || return 1
    PARTIAL=$dst
    printf '%s\n' "$dst" >"$MARKER"
    cp --preserve=timestamps -- "$src" "$dst" || return 1
    [[ $(stat -c %s -- "$dst") == $(stat -c %s -- "$src") ]] || return 1
    chmod 644 -- "$dst"
    PARTIAL=""
    rm -f -- "$MARKER"
}

# Deletes the half-copied file a crashed or killed earlier run left behind.
remove_leftover() {
    local f
    [[ -f $MARKER ]] || return 0
    f=$(head -n1 -- "$MARKER")
    if ((DRY_RUN)); then
        [[ -f $f ]] && log "Would delete $f, left half-copied by an interrupted run."
        LEFTOVER=$f                        # plan as if it were gone
        return 0
    fi
    if [[ -f $f ]]; then
        rm -f -- "$f"
        log "Deleted $f, left half-copied by an interrupted run; it is copied again."
    fi
    rm -f -- "$MARKER"
}

cleanup() {
    [[ -z $PARTIAL ]] || rm -f -- "$PARTIAL" "$MARKER"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

main() {
    parse_args "$@"
    # GNOME would suspend an idle machine mid-copy.
    if [[ -z ${COPY_VIDEOS_INHIBITED:-} && $DRY_RUN == 0 ]] && command -v systemd-inhibit >/dev/null; then
        COPY_VIDEOS_INHIBITED=1 exec systemd-inhibit --what=sleep:idle --who=copy-videos \
            --why="Copying videos" bash "${BASH_SOURCE[0]}" "$@"
    fi
    local bin
    for bin in lsblk findmnt find stat df od; do
        command -v "$bin" >/dev/null || die "Missing: $bin"
    done
    MARKER=$DEST/.copy-videos-partial
    TEMP_DIR=$DEST/temp
    find_sources
    remove_leftover
    plan

    local total=0 n=${#PLAN_SRC[@]} i s avail
    for s in "${PLAN_SIZE[@]}"; do total=$((total + s)); done
    local already=""
    ((SKIPPED == 0)) || already="; $SKIPPED already there"
    if ((n == 0)); then
        log "No new videos to copy into $DEST$already."
    else
        log "$n video(s), $(human "$total"), to copy into $DEST$already."
        ((PARTS == 0)) || log "$PARTS of them are zip volumes of split videos, collected in $TEMP_DIR."
    fi

    if ((DRY_RUN)); then
        for i in "${!PLAN_SRC[@]}"; do
            printf '%10s  %s\n            -> %s\n' "$(human "${PLAN_SIZE[i]}")" "${PLAN_SRC[i]}" "${PLAN_DST[i]}"
        done
        ((PARTS == 0)) || log "Split videos whose last volume arrives are joined into $DEST after copying."
        return 0
    fi

    if ((n)); then
        avail=$(free_space)
        ((total < avail)) ||
            die "Not enough space: $(human "$total") to copy, $(human "$avail") free in $DEST."
    fi

    local failed=0 copied=0 done_bytes=0
    for i in "${!PLAN_SRC[@]}"; do
        log "[$((i + 1))/$n] ${PLAN_SRC[i]} ($(human "${PLAN_SIZE[i]}"))"
        if copy_one "${PLAN_SRC[i]}" "${PLAN_DST[i]}"; then
            copied=$((copied + 1)); done_bytes=$((done_bytes + PLAN_SIZE[i]))
        else
            log "  FAILED; left out. (A scratched disc or a dying drive?)"
            cleanup; PARTIAL=""
            failed=$((failed + 1))
        fi
    done
    if ((n)); then
        log "Copied $copied video(s), $(human "$done_bytes"), into $DEST."
        ((failed == 0)) || log "$failed video(s) could not be copied (see above)."
    fi

    if ((POWER_OFF)) && ((${#FOLDERS[@]} == 0)); then
        if ((failed)); then
            log "Not powering the drives off: some copies failed."
        else
            "$HERE/usb-mount.sh" --off || true
        fi
    fi
    # After the copies (and the drives): joining a set only reads DEST.
    finish_sets || failed=$((failed + 1))
    ((failed == 0))
}

main "$@"
