#!/usr/bin/env bash
#
# svc-nice.sh - raises or lowers the CPU priority (nice value) of a systemd
# service, for this session only or permanently. System and user services.
# Linux (systemd); Fedora/GNOME.
#
#   1. The service is found from loosely typed text: case, spaces, "-", "_",
#      "." and the ".service" suffix are ignored, and any part of the name
#      matches ("SSH d" finds sshd.service). When several services match, a
#      numbered menu shows each one's scope, state and current nice.
#   2. The change is "up" (higher priority, nice -5), "down" (lower priority,
#      nice +5), "=N" (an exact value) or "reset" (back to the default). The
#      result is kept within -20..19.
#   3. Session only: every process of the service gets the new nice through
#      renice. It lasts until the service restarts.
#      Permanent: a drop-in (50-svc-nice.conf, with Nice=N) is written under
#      /etc/systemd/system (system services) or ~/.config/systemd/user (user
#      services), systemd reloads its units, and the running processes are
#      reniced as well, so no restart is needed.
#      A user service with a negative nice also needs the user manager's
#      RLIMIT_NICE raised: without it systemd --user quietly starts the
#      service at nice 0. A LimitNICE= drop-in for user@UID.service (sudo) is
#      written; it applies from the next login. Reset leaves it in place.
#   4. Reset removes the drop-in (after asking) and puts the processes back to
#      the service's own default. With --session and a drop-in present, it only
#      goes back to the drop-in's value and keeps the file.
#
#   sudo is used only when needed: system services, or a nice lower than the
#   current one (raising priority). Anything not given on the command line is
#   asked for. -n shows what would be done and changes nothing.
#   Only the CPU is covered: ionice has no effect with the "none" I/O scheduler
#   of NVMe drives.
#
# Usage: svc-nice.sh [QUERY] [up|down|=N|reset] [--session|--permanent] [--user] [-n]
#                                                       (see --help)

set -euo pipefail
export LC_ALL=C.UTF-8

DROPIN_NAME=50-svc-nice.conf
STEP=5
USAGE='svc-nice.sh [QUERY] [up|down|=N|reset] [--session|--permanent] [--user] [-n]'

usage() {
    cat <<EOF
Usage: $USAGE

Raises or lowers the CPU priority (nice) of a systemd service.

  QUERY         part of the service name; case, spaces, "-", "_", "." and the
                ".service" suffix are ignored ("SSH d" finds sshd.service).
                Several matches show a numbered menu.
  up            higher priority: nice $((-STEP)) from the current value
  down          lower priority: nice +$STEP from the current value
  =N            exact nice value (-20..19), e.g. =10 or =-3
  reset         back to the service's default nice. Removes the drop-in (after
                asking) unless --session is given and a drop-in exists; then
                it only goes back to the drop-in's value.

  --session     only the running processes; lasts until the service restarts
  --permanent   writes the drop-in <unit>.d/$DROPIN_NAME (Nice=N) and
                reloads systemd; the running processes are reniced too.
                A user service below nice 0 also gets LimitNICE= on
                user@UID.service (sudo; from the next login), or systemd
                --user would start it at nice 0
  --user        only user services (default: system and user services)
  -n, --dry-run show what would be done, change nothing
  -h, --help    this text

Anything missing (service, action, session or permanent) is asked for.
The value is clamped to -20..19. A stopped service has no processes to renice;
--permanent still writes the drop-in. sudo is used only for system services
or when the nice gets lower than the current one.
EOF
}

die() { printf 'svc-nice: %s\n' "$*" >&2; exit 1; }
die_usage() { printf 'svc-nice: %s\nUsage: %s\n' "$*" "$USAGE" >&2; exit 2; }

QUERY_WORDS=()
ACTION=""          # up | down | set | reset
VALUE=""
MODE=""            # session | permanent
USER_ONLY=0
DRY=0

while (($#)); do
    case $1 in
        -h|--help) usage; exit 0 ;;
        -n|--dry-run) DRY=1 ;;
        --user) USER_ONLY=1 ;;
        --session|--permanent)
            [[ -z $MODE || $MODE == "${1#--}" ]] || die_usage "--session and --permanent are exclusive"
            MODE=${1#--} ;;
        up|down|reset)
            [[ -z $ACTION ]] || die_usage "only one action allowed"
            ACTION=$1 ;;
        =*)
            [[ -z $ACTION ]] || die_usage "only one action allowed"
            [[ ${1#=} =~ ^-?[0-9]+$ ]] || die_usage "invalid value '$1' (expected =N, an integer)"
            ACTION="set"; VALUE=${1#=} ;;
        -*) die_usage "unknown option '$1'" ;;
        *) QUERY_WORDS+=("$1") ;;
    esac
    shift
done
QUERY="${QUERY_WORDS[*]:-}"

# ---------------------------------------------------------------- helpers

have_tty() { { : </dev/tty; } 2>/dev/null; }

# ask WHAT PROMPT: reads an answer from the terminal into REPLY.
ask() {
    have_tty || die_usage "$1 not given and there is no terminal to ask on"
    read -r -p "$2" REPLY </dev/tty
}

# norm TEXT: lowercase, no ".service" suffix, no spaces, "-", "_" or ".".
norm() {
    local s=${1,,}
    s=${s%.service}
    NORM=${s//[ ._-]/}
}

# run CMD...: prints the command instead of running it with -n.
run() {
    if ((DRY)); then printf '+ %s\n' "$*"; else "$@"; fi
}

clamp() {
    local n=$1
    ((n < -20)) && n=-20
    ((n > 19)) && n=19
    echo "$n"
}

# sysctl_scope SCOPE ARGS...: systemctl for the system or the user manager.
sysctl_scope() {
    local scope=$1; shift
    if [[ $scope == user ]]; then systemctl --user "$@"; else systemctl "$@"; fi
}

# list_units SCOPE: service names of that scope, one per line (no templates).
list_units() {
    local scope=$1
    {
        sysctl_scope "$scope" list-units --type=service --all --plain --no-legend --no-pager
        sysctl_scope "$scope" list-unit-files --type=service --plain --no-legend --no-pager
    } 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i ~ /\.service$/) { if ($i !~ /@\.service$/) print $i; break } }' | sort -u || true
}

# props SCOPE UNIT: sets P_STATE, P_NICE, P_CG, P_MAIN and PIDS (processes) /
# TIDS (threads) from systemd and the cgroup.
props() {
    local scope=$1 unit=$2 k v
    P_STATE=""; P_NICE=""; P_CG=""; P_MAIN=0
    while IFS="=" read -r k v; do
        case $k in
            ActiveState) P_STATE=$v ;;
            Nice) P_NICE=$v ;;
            ControlGroup) P_CG=$v ;;
            MainPID) P_MAIN=$v ;;
        esac
    done < <(sysctl_scope "$scope" show -p ActiveState -p Nice -p ControlGroup -p MainPID "$unit" 2>/dev/null || true)
    P_NICE=${P_NICE:-0}
    PIDS=(); TIDS=()
    local dir=/sys/fs/cgroup$P_CG
    if [[ -n $P_CG && -d $dir ]]; then
        mapfile -t PIDS < <(find "$dir" -name cgroup.procs -exec cat {} + 2>/dev/null | sort -un || true)
        mapfile -t TIDS < <(find "$dir" -name cgroup.threads -exec cat {} + 2>/dev/null | sort -un || true)
    fi
}

# running_nice: nice of the running processes ("5" or "0,5"), "-" if none.
running_nice() {
    ((${#PIDS[@]})) || { echo "-"; return; }
    local out
    out=$(ps -o ni= -p "$(IFS=,; echo "${PIDS[*]}")" 2>/dev/null | tr -d ' ' | sort -un | paste -sd, || true)
    echo "${out:--}"
}

dropin_dir() {
    if [[ $1 == user ]]; then
        echo "$HOME/.config/systemd/user/$2.d"
    else
        echo "/etc/systemd/system/$2.d"
    fi
}

# ---------------------------------------------------------------- 1. search

[[ -n $QUERY ]] || { ask "service" "Service (part of the name): "; QUERY=$REPLY; }
norm "$QUERY"; Q=$NORM
[[ -n $Q ]] || die_usage "empty search text"

SCOPES=(user)
((USER_ONLY)) || SCOPES=(system user)

M_SCOPE=(); M_UNIT=()
for sc in "${SCOPES[@]}"; do
    while IFS= read -r u; do
        [[ -n $u ]] || continue
        norm "$u"
        [[ $NORM == *"$Q"* ]] || continue
        M_SCOPE+=("$sc"); M_UNIT+=("$u")
    done < <(list_units "$sc")
done

((${#M_UNIT[@]})) || die "no service matches '$QUERY'"

if ((${#M_UNIT[@]} == 1)); then
    IDX=0
else
    printf 'Services matching "%s":\n' "$QUERY" >&2
    for i in "${!M_UNIT[@]}"; do
        props "${M_SCOPE[i]}" "${M_UNIT[i]}"
        printf '%3d) %-6s %-9s nice=%-5s %s\n' $((i + 1)) "${M_SCOPE[i]}" "${P_STATE:-?}" "$(running_nice)" "${M_UNIT[i]}" >&2
    done
    ask "service" "Number: "
    if ! [[ $REPLY =~ ^[0-9]+$ ]] || ((REPLY < 1 || REPLY > ${#M_UNIT[@]})); then die "invalid choice '$REPLY'"; fi
    IDX=$((REPLY - 1))
fi
SCOPE=${M_SCOPE[IDX]}
UNIT=${M_UNIT[IDX]}

# ---------------------------------------------------------------- 2. current nice

props "$SCOPE" "$UNIT"
CUR_RUN=$(running_nice)
echo "$UNIT ($SCOPE): state=${P_STATE:-?}, configured Nice=$P_NICE, running nice=$CUR_RUN"

# base for up/down: the main process, else the first one, else the setting
BASE=$P_NICE
if ((${#PIDS[@]})); then
    first=${PIDS[0]}
    ((P_MAIN > 0)) && first=$P_MAIN
    BASE=$(ps -o ni= -p "$first" 2>/dev/null | tr -d ' ' || true)
    BASE=${BASE:-$P_NICE}
fi

# ---------------------------------------------------------------- 3. what to do

if [[ -z $ACTION ]]; then
    printf '  1) up     (higher priority, %d)\n  2) down   (lower priority, +%d)\n  3) exact value\n  4) reset  (back to the default)\n' "$((-STEP))" "$STEP" >&2
    ask "action" "Action [1-4]: "
    case $REPLY in
        1|up) ACTION=up ;;
        2|down) ACTION=down ;;
        3|exact|set) ACTION="set" ;;
        4|reset) ACTION=reset ;;
        *) die "invalid choice '$REPLY'" ;;
    esac
fi
if [[ $ACTION == set && -z $VALUE ]]; then
    ask "value" "Nice value (-20..19): "
    [[ $REPLY =~ ^-?[0-9]+$ ]] || die "invalid value '$REPLY'"
    VALUE=$REPLY
fi

DROPIN_DIR=$(dropin_dir "$SCOPE" "$UNIT")
DROPIN=$DROPIN_DIR/$DROPIN_NAME
HAS_DROPIN=0
[[ -f $DROPIN ]] && HAS_DROPIN=1

# reset needs no mode: it follows the drop-in unless --session is given
if [[ $ACTION != reset && -z $MODE ]]; then
    printf '  1) session only (until the service restarts)\n  2) permanent (drop-in, no restart needed)\n' >&2
    ask "mode" "Mode [1-2]: "
    case $REPLY in
        1|session) MODE=session ;;
        2|permanent) MODE=permanent ;;
        *) die "invalid choice '$REPLY'" ;;
    esac
fi

# privilege helper for the parts that touch the system manager
SYS=()
if [[ $SCOPE == system ]] && ((EUID != 0)); then SYS=(sudo); fi

reload() {
    if [[ $SCOPE == user ]]; then run systemctl --user daemon-reload
    else run "${SYS[@]}" systemctl daemon-reload; fi
}

# ---------------------------------------------------------------- 4. compute target

TARGET=""
REMOVE_DROPIN=0
case $ACTION in
    up)   TARGET=$(clamp $((BASE - STEP))) ;;
    down) TARGET=$(clamp $((BASE + STEP))) ;;
    set)  TARGET=$(clamp "$VALUE") ;;
    reset)
        if [[ $MODE == session ]]; then
            # the drop-in (if any) is the permanent setting: keep it
            TARGET=$P_NICE
        elif ((HAS_DROPIN)); then
            REMOVE_DROPIN=1
        else
            [[ $MODE == permanent ]] && echo "No drop-in at $DROPIN, nothing to remove."
            TARGET=$P_NICE
        fi ;;
esac

if ((REMOVE_DROPIN)); then
    if ((DRY)); then
        echo "Would ask to remove $DROPIN"
    else
        ask "confirmation" "Remove $DROPIN? [y/N] "
        [[ $REPLY =~ ^[yY]([eE][sS])?$ ]] || die "aborted"
    fi
    run "${SYS[@]}" rm -f "$DROPIN"
    run "${SYS[@]}" rmdir --ignore-fail-on-non-empty "$DROPIN_DIR"
    reload
    if ((DRY)); then
        echo "Would renice running processes to the unit's default Nice (read again after the reload)"
        TARGET=""
    else
        props "$SCOPE" "$UNIT"
        TARGET=$P_NICE
    fi
fi

# ---------------------------------------------------------------- 5. apply

if [[ $ACTION == up || $ACTION == down || $ACTION == set ]]; then
    echo "Nice: $BASE -> $TARGET ($MODE)"
fi

if [[ $MODE == permanent && $ACTION != reset ]]; then
    run "${SYS[@]}" mkdir -p "$DROPIN_DIR"
    if ((DRY)); then
        printf '+ write %s: [Service] Nice=%s\n' "$DROPIN" "$TARGET"
    else
        printf '[Service]\nNice=%s\n' "$TARGET" | "${SYS[@]}" tee "$DROPIN" >/dev/null
        echo "Wrote $DROPIN"
    fi
    reload
    # The user manager runs without privileges: RLIMIT_NICE is 0, so it can't
    # lower a service's nice below 0 and quietly starts it at the closest value
    # it may use (0). Raise the limit of this user's manager (user@UID) so the
    # drop-in holds after a reboot. An RLIMIT_NICE of r allows nice 20-r.
    if [[ $SCOPE == user ]] && ((TARGET < 0)); then
        need_lim=$((20 - TARGET))
        cur_lim=$(systemctl show -p LimitNICE --value "user@$UID.service" 2>/dev/null || true)
        [[ $cur_lim =~ ^[0-9]+$ ]] || cur_lim=0
        if ((cur_lim < need_lim)); then
            mgr_dir=/etc/systemd/system/user@$UID.service.d
            MGR=()
            ((EUID != 0)) && MGR=(sudo)
            run "${MGR[@]}" mkdir -p "$mgr_dir"
            if ((DRY)); then
                printf '+ write %s: [Service] LimitNICE=%s\n' "$mgr_dir/$DROPIN_NAME" "$need_lim"
            else
                printf '# svc-nice: lets the user manager start services down to nice %s\n[Service]\nLimitNICE=%s\n' \
                    "$TARGET" "$need_lim" | "${MGR[@]}" tee "$mgr_dir/$DROPIN_NAME" >/dev/null
                echo "Wrote $mgr_dir/$DROPIN_NAME (LimitNICE=$need_lim, nice down to $TARGET)"
            fi
            run "${MGR[@]}" systemctl daemon-reload
            echo "A negative nice for a user service takes effect from the next login (or reboot)."
        fi
    fi
fi

if [[ -z $TARGET ]]; then
    exit 0
fi

if ((${#TIDS[@]} == 0)); then
    echo "$UNIT is not running: no processes to renice."
    exit 0
fi

# sudo only when needed: system services, or lowering the nice value
RN=()
need=0
[[ $SCOPE == system ]] && need=1
((TARGET < 0)) && need=1
for n in ${CUR_RUN//,/ }; do
    [[ $n =~ ^-?[0-9]+$ ]] && ((TARGET < n)) && need=1
done
if ((need && EUID != 0)); then RN=(sudo); fi

# threads, not just processes: renice -p affects a single thread
run "${RN[@]}" renice -n "$TARGET" -p "${TIDS[@]}"
