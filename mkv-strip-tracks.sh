#!/usr/bin/env bash
#
# mkv-strip-tracks.sh - keeps only the movie's original-language audio and the
# English subtitles in MKV files. Video, chapters and attachments are kept
# untouched (nothing is re-encoded; mkvmerge just remuxes). --sub-lang keeps
# subtitles in other languages too, --audio-lang picks the audio languages
# (e.g. original and dub) instead of the original. Commentary tracks (audio
# and subtitles) are removed even in those languages: found by the Matroska
# "commentary" flag or "comment" in the track name (also "comentário",
# "kommentar"); --keep-commentary keeps them.
#
# Without --audio-lang, the original language comes from, in order:
#   1. tracks the file itself flags as original (Matroska "original" flag)
#   2. Wikidata, looked up by the title and year in the file name
# A file whose audio tracks all share one language needs no lookup.
#
# The new file is written beside the original, checked, and only then replaces
# it, so you need free space for one extra copy of the movie.
#
# Usage: mkv-strip-tracks.sh [options] FILE.mkv|FOLDER...   (see --help)
#
# A folder means the .mkv files directly in it; -r goes into subfolders too.

set -euo pipefail

# Resolve this script's own directory, following symlinks.
SOURCE="${BASH_SOURCE[0]}"
while [ -L "$SOURCE" ]; do
    DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
    SOURCE="$(readlink "$SOURCE")"
    [[ $SOURCE != /* ]] && SOURCE="$DIR/$SOURCE"
done
SCRIPT_DIR="$(cd -P "$(dirname "$SOURCE")" && pwd)"
PY_DIR="$SCRIPT_DIR/lib/python"

# shellcheck source=lib/preflight.sh
. "$SCRIPT_DIR/lib/preflight.sh"
preflight mkvmerge jq || exit 1

LOOKUP=("$PY_DIR/.venv/bin/python" -I "$PY_DIR/original-language.py")

KEEP_UND=no
KEEP_COMMENTARY=no
RECURSIVE=no
COMMENTARY_RE='comment|coment[aá]rio|kommentar'
DRY_RUN=no
AUDIO_ARGS=()
SUB_ARGS=()

log() { printf '[mkv-strip-tracks] %s\n' "$*" >&2; }
die() { log "ERROR: $1"; exit "${2:-1}"; }

usage() {
    cat <<HELP
Usage: ${0##*/} [options] FILE.mkv|FOLDER...

Keeps only the original-language audio and the English subtitles, in place,
and removes commentary tracks (audio and subtitles) even in those languages.
A FOLDER means the .mkv files directly in it; -r goes into subfolders too.

Unless --audio-lang says which audio to keep, the original language is taken
from tracks the file flags as original, else looked up on Wikidata by the
title and year in the file name (e.g. "Parasite.2019.1080p.mkv" -> Korean).
Files where every audio track has the same language need no lookup.

Options:
  -a, --audio-lang CODES
                   audio languages to keep, comma-separated or repeated
                   (e.g. ja,pt); replaces the original language, skipping the
                   lookup, and applies to every file given
  -s, --sub-lang CODES
                   subtitle languages to keep, comma-separated or repeated
                   (e.g. pt,en); replaces the English default, so list
                   en too if you want it
  --keep-und       also keep tracks with no language set ("und")
  --keep-commentary
                   keep commentary tracks (flagged as commentary, or with
                   "comment" in the name), which are removed by default
  -r, --recursive  also go into subfolders of a FOLDER
  -n, --dry-run    only show what would be kept and removed
  -h, --help       this text

A file is skipped (left untouched) when the language cannot be found or no
audio track is in it; --audio-lang or --keep-und usually sorts that out.
HELP
}

FILES=()
while [ $# -gt 0 ]; do
    case "$1" in
        -a|--audio-lang) [ $# -ge 2 ] || die "$1 needs a language code"; AUDIO_ARGS+=("$2"); shift ;;
        --audio-lang=*) AUDIO_ARGS+=("${1#*=}") ;;
        -s|--sub-lang) [ $# -ge 2 ] || die "$1 needs a language code"; SUB_ARGS+=("$2"); shift ;;
        --sub-lang=*) SUB_ARGS+=("${1#*=}") ;;
        --keep-und) KEEP_UND=yes ;;
        --keep-commentary) KEEP_COMMENTARY=yes ;;
        -r|--recursive) RECURSIVE=yes ;;
        -n|--dry-run) DRY_RUN=yes ;;
        -h|--help) usage; exit 0 ;;
        --) shift; FILES+=("$@"); break ;;
        -*) die "unknown option: $1 (see --help)" ;;
        *) FILES+=("$1") ;;
    esac
    shift
done
[ ${#FILES[@]} -gt 0 ] || { usage >&2; exit 1; }

# resolve_langs OPTION VALUE...: turns the comma-separated language lists into
# LANG_CODES ("jpn ja por pt ") and LANG_NAMES ("Japanese, Portuguese").
resolve_langs() {
    local opt="$1" list c line
    shift
    LANG_CODES="" LANG_NAMES=""
    IFS=, read -r -a list <<<"$(IFS=,; echo "$*")"
    for c in "${list[@]}"; do
        [ -n "$c" ] || continue
        line=$("${LOOKUP[@]}" --code "$c") || die "unknown language: $c"
        LANG_CODES+="${line%%$'\t'*} "
        LANG_NAMES+="${LANG_NAMES:+, }${line#*$'\t'}"
    done
    [ -n "$LANG_CODES" ] || die "$opt needs at least one language"
}

# Audio languages to keep: the original (found per file) unless --audio-lang
# is given.
AUDIO_CODES="" AUDIO_NAMES=""
if [ ${#AUDIO_ARGS[@]} -gt 0 ]; then
    resolve_langs --audio-lang "${AUDIO_ARGS[@]}"
    AUDIO_CODES=$LANG_CODES AUDIO_NAMES=$LANG_NAMES
fi

# Subtitle languages to keep: "eng en" unless --sub-lang is given.
SUB_CODES="eng en" SUB_NAMES="English"
if [ ${#SUB_ARGS[@]} -gt 0 ]; then
    resolve_langs --sub-lang "${SUB_ARGS[@]}"
    SUB_CODES=$LANG_CODES SUB_NAMES=$LANG_NAMES
fi

# jq: decides keep/drop per track.
#   $audio   space-separated ISO 639 codes of the audio languages to keep
#   $subs    space-separated ISO 639 codes of the subtitle languages to keep
#   $flagged "yes" to keep exactly the audio tracks flagged as original
#   $und     "yes" to keep tracks with no language
#   $ncom    "yes" to drop commentary tracks; $cre the name pattern for them
JQ_DEFS='
  def lang: (.properties.language // "und");
  def ietf: (.properties.language_ietf // "");
  def is_und: lang == "und" and (ietf == "" or ietf == "und");
  def is_lang($codes):
    lang as $l | (ietf | split("-") | .[0] // "") as $p
    | ($codes | index([$l]) != null or index([$p]) != null);
  def is_commentary:
    .properties.flag_commentary == true
    or ((.properties.track_name // "") | test($cre; "i"));
  def keep:
    ($audio | split(" ") | map(select(. != ""))) as $a
    | if $ncom == "yes" and is_commentary then false
      else
        (if .type == "audio" then
           if $flagged == "yes" then .properties.flag_original == true
           else is_lang($a) end
         else is_lang($subs | split(" ") | map(select(. != ""))) end)
        or ($und == "yes" and is_und)
      end;
'

# Prints "id<TAB>type<TAB>lang<TAB>keep<TAB>name" per audio/subtitle track
# (name last: it may be empty, and read collapses consecutive tabs).
list_tracks() {
    jq -r --arg audio "$2" --arg flagged "$3" --arg subs "$SUB_CODES" --arg und "$KEEP_UND" \
        --arg ncom "$([ "$KEEP_COMMENTARY" = yes ] && echo no || echo yes)" --arg cre "$COMMENTARY_RE" "$JQ_DEFS"'
      .tracks[] | select(.type == "audio" or .type == "subtitles")
      | [.id, .type, (.properties.language_ietf // .properties.language // "und"),
         (if keep then "keep" else "drop" end), (.properties.track_name // "")]
      | @tsv' <<<"$1"
}

count_type() { jq --arg t "$2" '[.tracks[] | select(.type == $t)] | length' <<<"$1"; }

process() {
    local src="$1"
    [ -f "$src" ] || { log "skip: '$src' does not exist"; return 1; }
    case "${src,,}" in
        *.mkv|*.mka|*.mk3d) ;;
        *) log "skip: '$src' is not an MKV"; return 1 ;;
    esac

    local info
    info=$(mkvmerge -J "$src") || { log "skip: mkvmerge could not read '$src'"; return 1; }
    log "$src"
    log "  subtitles kept: $SUB_NAMES"

    # Decide the audio languages to keep.
    local audio="" flagged=no
    local n_flagged n_langs
    n_flagged=$(jq '[.tracks[] | select(.type == "audio" and .properties.flag_original == true)] | length' <<<"$info")
    n_langs=$(jq '[.tracks[] | select(.type == "audio")
                   | (.properties.language_ietf // .properties.language // "und")] | unique | length' <<<"$info")
    if [ -n "$AUDIO_CODES" ]; then
        audio=$AUDIO_CODES
        log "  audio kept: $AUDIO_NAMES (--audio-lang)"
    elif [ "$n_flagged" -gt 0 ]; then
        flagged=yes
        log "  original language: the track(s) flagged as original in the file"
    elif [ "$n_langs" -le 1 ]; then
        # One language (or no audio): nothing to choose, keep all audio.
        audio=$(jq -r '[.tracks[] | select(.type == "audio")
                       | (.properties.language_ietf // .properties.language // "und")
                       | split("-")[0]] | unique | join(" ")' <<<"$info")
        log "  single audio language, no lookup needed"
    else
        local alt out rc=0
        alt=$(jq -r '.container.properties.title // ""' <<<"$info")
        out=$("${LOOKUP[@]}" "$src" ${alt:+--alt "$alt"} 2> >(sed 's/^/  /' >&2)) || rc=$?
        if [ "$rc" -ne 0 ] || [ -z "$out" ]; then
            log "  skip: original language unknown; rerun with --audio-lang CODE"
            return 1
        fi
        audio=$(cut -f1 <<<"$out" | tr '\n' ' ')
        log "  original language: $(cut -f2 <<<"$out" | paste -sd, - | sed 's/,/, /g')"
    fi

    local audio_keep=() sub_keep=() audio_total=0 dropped=0
    local id type lang verdict name
    while IFS=$'\t' read -r id type lang verdict name; do
        [ -n "$id" ] || continue
        printf '    %-4s #%-3s %-9s %-6s %s\n' "$verdict" "$id" "$type" "$lang" "$name" >&2
        if [ "$type" = audio ]; then
            audio_total=$((audio_total + 1))
            [ "$verdict" = keep ] && audio_keep+=("$id")
        else
            [ "$verdict" = keep ] && sub_keep+=("$id")
        fi
        [ "$verdict" = drop ] && dropped=$((dropped + 1))
    done < <(list_tracks "$info" "$audio" "$flagged")

    if [ "$audio_total" -gt 0 ] && [ ${#audio_keep[@]} -eq 0 ]; then
        log "  skip: no audio track in the language(s) to keep; check --audio-lang,"
        log "        or use --keep-und if that track simply has no language set, or"
        log "        --keep-commentary if the only one is a commentary"
        return 1
    fi
    if [ "$dropped" -eq 0 ]; then
        log "  nothing to remove"
        return 0
    fi
    if [ "$DRY_RUN" = yes ]; then
        log "  dry run: would remove $dropped track(s)"
        return 0
    fi

    local args=()
    if [ ${#audio_keep[@]} -gt 0 ]; then
        args+=(--audio-tracks "$(IFS=,; echo "${audio_keep[*]}")")
    else
        args+=(--no-audio)
    fi
    if [ ${#sub_keep[@]} -gt 0 ]; then
        args+=(--subtitle-tracks "$(IFS=,; echo "${sub_keep[*]}")")
    else
        args+=(--no-subtitles)
    fi

    local dir base tmp
    dir=$(dirname -- "$src")
    base=$(basename -- "$src")
    tmp="$dir/.${base%.*}.stripped.tmp.mkv"
    rm -f -- "$tmp"

    # mkvmerge has no "--"; a ./ prefix keeps a name starting with - from
    # being read as an option. It exits 1 on warnings (file still fine), 2 on
    # errors.
    local in="$src" rc=0
    case "$in" in -*) in="./$in" ;; esac
    mkvmerge --quiet -o "$tmp" "${args[@]}" "$in" || rc=$?
    if [ "$rc" -ge 2 ] || [ ! -s "$tmp" ]; then
        rm -f -- "$tmp"
        log "  ERROR: mkvmerge failed (exit $rc); original left untouched"
        return 1
    fi

    # Verify: right number of tracks of each kind, video intact, same length.
    local out
    out=$(mkvmerge -J "$tmp") || { rm -f -- "$tmp"; log "  ERROR: cannot read result"; return 1; }
    local ok=yes
    [ "$(count_type "$out" audio)" -eq ${#audio_keep[@]} ] || ok=no
    [ "$(count_type "$out" subtitles)" -eq ${#sub_keep[@]} ] || ok=no
    [ "$(count_type "$out" video)" -eq "$(count_type "$info" video)" ] || ok=no
    local d_in d_out
    d_in=$(jq '.container.properties.duration // 0' <<<"$info")
    d_out=$(jq '.container.properties.duration // 0' <<<"$out")
    # Durations are in ns; allow 2 s of difference.
    [ $(( d_in > d_out ? d_in - d_out : d_out - d_in )) -le 2000000000 ] || ok=no
    if [ "$ok" = no ]; then
        rm -f -- "$tmp"
        log "  ERROR: result failed verification; original left untouched"
        return 1
    fi

    local before after
    before=$(stat -c %s -- "$src")
    after=$(stat -c %s -- "$tmp")
    touch -r "$src" -- "$tmp"
    mv -f -- "$tmp" "$src"
    log "  done: removed $dropped track(s), $(( (before - after) / 1048576 )) MiB saved"
}

# Expand folders into the .mkv files inside them (sorted; subfolders with -r).
EXPANDED=()
DEPTH=(-maxdepth 1)
[ "$RECURSIVE" = no ] || DEPTH=()
for f in "${FILES[@]}"; do
    if [ -d "$f" ]; then
        found=0
        while IFS= read -r -d '' m; do
            EXPANDED+=("$m"); found=$((found + 1))
        done < <(find "$f" "${DEPTH[@]}" -type f -iname '*.mkv' ! -name '.*.stripped.tmp.mkv' -print0 | sort -z)
        [ "$found" -gt 0 ] || log "no .mkv files in '$f'"
    else
        EXPANDED+=("$f")
    fi
done
[ ${#EXPANDED[@]} -gt 0 ] || die "nothing to process"

failed=0
for f in "${EXPANDED[@]}"; do
    process "$f" || failed=$((failed + 1))
done
[ "$failed" -eq 0 ] || { log "$failed file(s) not processed"; exit 1; }
