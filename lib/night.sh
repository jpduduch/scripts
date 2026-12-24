# night.sh - the --night option of mkv-shrink.sh and bd-encode.sh: a quiet
# machine while they run. Sourced, never executed. The caller provides log.

NIGHT_LIB=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")

# night_hold NAME: holds the system's power-saver profile for the script NAME
# until it ends, however it ends (the helper's stdin closes with it). Non-zero
# (said why) when it cannot. Call it once, from the main shell.
#
# Fewer threads would not make it quiet: the turbo clocks the cores left
# higher, and 4 threads ran as hot as 12 (99 C on an i7-10750H; 60 C with the
# power-saver profile).
night_hold() {
    local fd reply=""
    coproc NIGHT_HOLD { exec /usr/bin/python3 "$NIGHT_LIB/power-saver-hold.py" "$1" 2>&1; }
    # (bash unsets NIGHT_HOLD if the helper is gone already.)
    fd=${NIGHT_HOLD[0]:-}
    [ -z "$fd" ] || read -r reply <&"$fd" || true
    if [ "$reply" != ok ]; then
        log "--night cannot hold the power-saver profile: ${reply:-the helper did not start} (needs python3-gobject and tuned-ppd or power-profiles-daemon)"
        return 1
    fi
    log "night mode: power-saver profile while this runs"
}
