# Blu-ray disc sizes: what a blank disc holds, and the question asking which
# one. Shared by bd-pack.sh and bd-encode.sh. Sourced, never executed.
#
# The caller provides:
#   die MSG                 logs MSG and exits

# Kept free for the ISO 9660/Joliet filesystem: what bd-burn.sh and
# bd-split.sh set aside.
FS_RESERVE=$((32 * 1024 * 1024))

# set_capacity GB: sets CAP_NAME and USABLE (the bytes files can take) for a
# 25, 50 or 100 GB disc; fails for any other size. The capacities are the
# 2048-byte sectors a blank BD-R holds.
set_capacity() {
    local sectors
    case $1 in
        25) sectors=12219392; CAP_NAME="25 GB single layer" ;;
        50) sectors=24438784; CAP_NAME="50 GB dual layer" ;;
        100) sectors=48878592; CAP_NAME="100 GB BDXL" ;;
        *) return 1 ;;
    esac
    USABLE=$((sectors * 2048 - FS_RESERVE))
}

# Asks which disc, on stderr, and sets what set_capacity sets.
choose_capacity() {
    local reply
    echo "Which Blu-ray disc?" >&2
    echo "  1) 25 GB  - single layer" >&2
    echo "  2) 50 GB  - dual layer" >&2
    echo "  3) 100 GB - BDXL (triple layer)" >&2
    while :; do
        read -r -p "Choice [1-3]: " reply || die "No disc size was given."
        case $reply in
            1) set_capacity 25; return ;;
            2) set_capacity 50; return ;;
            3) set_capacity 100; return ;;
            *) echo "Please type 1, 2 or 3." >&2 ;;
        esac
    done
}
