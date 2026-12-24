# assert.sh - minimal assertion helpers for the bash tests. Sourced.
#
#   assert_eq EXPECTED ACTUAL MSG
#   assert_near EXPECTED ACTUAL TOL MSG
#   assert_ok MSG CMD...       CMD must succeed
#   assert_fail MSG CMD...     CMD must fail
#   assert_contains HAYSTACK NEEDLE MSG
#   holds, wait_holds N        how many programs hold a power profile (--night)
#   t_done                     prints "N passed, M failed"; exit 1 if any failed

T_PASS=0
T_FAIL=0

_t_ok() { T_PASS=$((T_PASS + 1)); printf '  ok    %s\n' "$1"; }
_t_bad() { T_FAIL=$((T_FAIL + 1)); printf '  FAIL  %s\n' "$1"; [ -z "${2:-}" ] || printf '        %s\n' "$2"; }

assert_eq() {
    if [ "$1" = "$2" ]; then _t_ok "$3"; else _t_bad "$3" "expected [$1], got [$2]"; fi
}

assert_near() {
    if awk -v e="$1" -v a="$2" -v t="$3" 'BEGIN { d = e - a; if (d < 0) d = -d; exit !(a != "" && d <= t) }'; then
        _t_ok "$4"
    else
        _t_bad "$4" "expected $1 +- $3, got [$2]"
    fi
}

assert_ok() {
    local msg=$1; shift
    if "$@"; then _t_ok "$msg"; else _t_bad "$msg" "command failed: $*"; fi
}

assert_fail() {
    local msg=$1; shift
    if "$@"; then _t_bad "$msg" "command succeeded: $*"; else _t_ok "$msg"; fi
}

assert_contains() {
    case $1 in
        *"$2"*) _t_ok "$3" ;;
        *) _t_bad "$3" "[$2] not found in: $(printf '%s' "$1" | tail -c 600)" ;;
    esac
}

# How many programs hold a power profile now.
holds() { busctl --system get-property org.freedesktop.UPower.PowerProfiles /org/freedesktop/UPower/PowerProfiles org.freedesktop.UPower.PowerProfiles ActiveProfileHolds | awk '{ print $2 }'; }
# wait_holds N: up to 10 s for the holds to be N; prints what they are.
wait_holds() { local k; for ((k = 0; k < 50; k++)); do [ "$(holds)" = "$1" ] && break; sleep 0.2; done; holds; }

t_done() {
    printf '%d passed, %d failed\n' "$T_PASS" "$T_FAIL"
    [ "$T_FAIL" -eq 0 ]
}
