#!/usr/bin/env bash
# Converte artigos de qualquer URL para Markdown ou RTF.
# Thin wrapper: runs convert-url-to-md.py with the interpreter from the shared
# virtualenv in lib/python/.venv, so no activation step is needed.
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
# shellcheck source=lib/open-folder.sh
. "$SCRIPT_DIR/lib/open-folder.sh"

# pandoc is only needed for RTF output, so only require it when -rtf is asked for.
# --no-open is passed on too: the Python script accepts it, so --help lists it.
EXTRA_TOOLS=""
OPEN_FOLDER=true
for _arg in "$@"; do
    case "$_arg" in
        -rtf)      EXTRA_TOOLS="pandoc" ;;
        --no-open) OPEN_FOLDER=false ;;
    esac
done
preflight $EXTRA_TOOLS || exit 1

# Progress goes to stderr and reaches the terminal as it happens; stdout only
# carries the final "Salvo: <path>" line (or --help), so it is captured to find
# the folder to open, then printed.
rc=0
OUTPUT="$("$PY_DIR/.venv/bin/python" "$PY_DIR/convert-url-to-md.py" "$@")" || rc=$?
if [ -n "$OUTPUT" ]; then printf '%s\n' "$OUTPUT"; fi
[ "$rc" -eq 0 ] || exit "$rc"

SAVED="$(printf '%s\n' "$OUTPUT" | sed -n 's/^Salvo: //p' | tail -n 1)"
if [ "$OPEN_FOLDER" = true ] && [ -n "$SAVED" ]; then
    open_folder "$(dirname "$SAVED")"
fi
