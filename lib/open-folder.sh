# Opens a folder in the desktop's file manager (Finder on macOS, whatever
# xdg-open picks on Linux). Sourced, never executed.
#
# open_folder DIR
#   Never fails the caller: with no desktop to show it on (an SSH session, or
#   Linux with no X11/Wayland display) or no opener installed, it prints where
#   the folder is and returns 0. The file manager is started detached, so the
#   script does not wait for its window.

open_folder() {
    local dir="$1"
    [ -d "$dir" ] || return 0

    if [ -n "${SSH_CONNECTION:-}" ] || [ -n "${SSH_TTY:-}" ]; then
        echo "📂 Pasta: $dir (sessão SSH, não abri o gerenciador de arquivos)"
        return 0
    fi

    case "$(uname -s)" in
        Darwin)
            open "$dir" >/dev/null 2>&1 || echo "📂 Pasta: $dir"
            ;;
        Linux)
            if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ]; then
                echo "📂 Pasta: $dir (sem tela gráfica, não abri o gerenciador de arquivos)"
            elif command -v xdg-open >/dev/null 2>&1; then
                (xdg-open "$dir" >/dev/null 2>&1 &)
            elif command -v gio >/dev/null 2>&1; then
                (gio open "$dir" >/dev/null 2>&1 &)
            else
                echo "📂 Pasta: $dir (instale xdg-utils para abri-la automaticamente)"
            fi
            ;;
        *)
            echo "📂 Pasta: $dir"
            ;;
    esac
    return 0
}
