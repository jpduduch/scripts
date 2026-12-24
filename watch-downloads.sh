#!/usr/bin/env bash
#
# watch-downloads.sh - waits for the downloads in a folder to finish, then
# powers off, reboots, suspends, or just exits 0 so another command can follow
# with &&. Linux only (systemd).
#
#   1. The action is chosen first (menu, or an option), so nobody has to be
#      there when the downloads end.
#   2. A download is incomplete while its temporary file exists: browsers,
#      qBittorrent, JDownloader and aria2 all rename or delete it at the end
#      (see PATTERNS). Subfolders are searched too.
#   3. Once none is left, GRACE seconds must pass with no new one before the
#      action runs: this covers download queues, and leaves time for Ctrl-C.
#   4. A scan that fails (folder gone, drive unplugged) never counts as
#      "finished".
#
# A cancelled download also removes its temporary file, so it counts as
# finished. A paused one keeps it, so the wait goes on (with a warning).
#
# Usage: watch-downloads.sh [ACTION] [--grace SECONDS] [FOLDER]

set -euo pipefail

INTERVAL=5          # seconds between scans
STALL=300           # seconds without progress before the warning
GRACE=60
RETRIES=20          # tries at the power action, 15 s apart
PATTERNS=('*.crdownload' '*.part' '*.partial' '*.opdownload' '*.!qB' '*.aria2')

usage() {
    cat <<'HELP'
Uso: watch-downloads.sh [AÇÃO] [--grace SEGUNDOS] [PASTA]

Espera os downloads incompletos da PASTA (padrão: a pasta de downloads do
usuário) terminarem e então executa a ação. Sem AÇÃO, mostra um menu.

  1, --poweroff   desligar
  2, --reboot     reiniciar
  3, --suspend    suspender
  4, --nothing    nada: sai com sucesso, para emendar outro comando com &&

  --grace N       segundos sem nenhum download novo antes da ação (padrão: 60)
  -h, --help      esta ajuda

Exemplos:
  watch-downloads.sh
  watch-downloads.sh --poweroff
  watch-downloads.sh --nothing && mkv-strip-tracks.sh ~/Downloads

Ctrl-C cancela, inclusive durante a contagem final. Sai com erro se não houver
nenhum download incompleto ao começar. Um download cancelado conta como
terminado; um pausado continua sendo esperado.
HELP
}

die() { echo "Erro: $*" >&2; exit 1; }
log() { clear_status; echo "$(date '+%T') $*"; }
notify() { command -v notify-send >/dev/null && notify-send -a watch-downloads "$1" "$2" 2>/dev/null || true; }

# The live line, on a terminal only.
status() { [[ ! -t 1 ]] || printf '\r\033[K%s' "$*"; }
clear_status() { status ""; }

# scan: sets COUNT, BYTES and SIGNATURE (changes whenever a download advances).
# Non-zero, with nothing set, if the folder could not be read in full.
scan() {
    local out
    out=$(find "$FOLDER" -ignore_readdir_race -type f \( "${MATCH[@]}" \) -printf '%s %T@ %i\n') || return 1
    SIGNATURE=$out
    read -r COUNT BYTES < <(awk 'NF { n++; b += $1 } END { printf "%d %.0f\n", n, b }' <<<"$out")
}

choose_action() {
    local answer
    [[ -t 0 ]] || die "sem terminal para o menu; passe a ação (veja --help)."
    cat <<'MENU'
Quando os downloads terminarem:
  1. Desligar
  2. Reiniciar
  3. Suspender
  4. Nada (sai com sucesso, para usar com &&)
MENU
    while true; do
        read -rp "Opção [1-4]: " answer || die "nenhuma opção escolhida."
        case $answer in
            1) ACTION=poweroff ;; 2) ACTION=reboot ;;
            3) ACTION=suspend ;; 4) ACTION=nothing ;;
            *) continue ;;
        esac
        return
    done
}

# Returns once no incomplete download has been seen for GRACE seconds.
wait_downloads() {
    local previous="" changed=$SECONDS empty_since="" stalled=no unreadable=no left
    while true; do
        if ! scan 2>/dev/null; then
            [[ $unreadable == yes ]] || log "Não consegui ler $FOLDER; tentando de novo."
            unreadable=yes empty_since=""
            sleep "$INTERVAL"
            continue
        fi
        unreadable=no
        if ((COUNT == 0)); then
            if [[ -z $empty_since ]]; then
                empty_since=$SECONDS
                log "Downloads terminados. $LABEL em $GRACE s (Ctrl-C cancela)."
                notify "Downloads terminados" "$LABEL em $GRACE s."
            fi
            left=$((GRACE - (SECONDS - empty_since)))
            ((left > 0)) || { clear_status; return 0; }
            status "$LABEL em $left s..."
            sleep "$((left < INTERVAL ? left : INTERVAL))"
            continue
        fi
        if [[ -n $empty_since ]]; then
            log "Novo download encontrado; esperando de novo."
            empty_since=""
        fi
        if [[ $SIGNATURE != "$previous" ]]; then
            previous=$SIGNATURE changed=$SECONDS stalled=no
        elif [[ $stalled == no ]] && ((SECONDS - changed >= STALL)); then
            stalled=yes
            log "Sem progresso há $((STALL / 60)) min: download pausado ou abandonado? Continuo esperando."
            notify "Downloads parados" "Sem progresso há $((STALL / 60)) min."
        fi
        status "$COUNT incompleto(s), $(numfmt --to=iec "$BYTES") em disco"
        sleep "$INTERVAL"
    done
}

# Something may be blocking the action for a moment (udisks unmounting a
# drive, a package update), so it is tried again for a few minutes.
run_action() {
    local try
    for ((try = 1; try <= RETRIES; try++)); do
        systemctl "$ACTION" && return 0
        ((try == RETRIES)) || { log "Não foi possível agora; nova tentativa em 15 s."; sleep 15; }
    done
    notify "watch-downloads falhou" "O sistema recusou: $ACTION."
    die "o sistema recusou a ação ($ACTION)."
}

ACTION="" FOLDER=""
while (($#)); do
    case $1 in
        -h|--help) usage; exit 0 ;;
        1|--poweroff) ACTION=poweroff ;;
        2|--reboot) ACTION=reboot ;;
        3|--suspend) ACTION=suspend ;;
        4|--nothing) ACTION=nothing ;;
        --grace)
            [[ ${2:-} =~ ^[0-9]+$ ]] || die "--grace precisa de um número de segundos."
            GRACE=$((10#$2)); shift ;;
        -*) die "opção desconhecida: $1 (veja --help)." ;;
        *) [[ -z $FOLDER ]] || die "só uma pasta por vez."; FOLDER=$1 ;;
    esac
    shift
done

if [[ -z $FOLDER ]]; then
    FOLDER=$(xdg-user-dir DOWNLOAD 2>/dev/null) || FOLDER=$HOME/Downloads
fi
[[ -d $FOLDER ]] || die "pasta não encontrada: $FOLDER"
FOLDER=$(realpath -- "$FOLDER")

MATCH=(-false)
for pattern in "${PATTERNS[@]}"; do MATCH+=(-o -iname "$pattern"); done

scan || die "não consegui ler $FOLDER por completo."
((COUNT > 0)) || die "nenhum download incompleto em $FOLDER."
[[ -n $ACTION ]] || choose_action
case $ACTION in
    poweroff) LABEL="Desligar" ;; reboot) LABEL="Reiniciar" ;;
    suspend) LABEL="Suspender" ;; nothing) LABEL="Encerrar o watcher" ;;
esac

# GNOME would suspend an idle machine mid-download. The lock is a background
# process, not a re-exec, because it must be released before suspending.
INHIBITOR=""
release_lock() { [[ -z $INHIBITOR ]] || kill "$INHIBITOR" 2>/dev/null || true; INHIBITOR=""; }
trap release_lock EXIT
if command -v systemd-inhibit >/dev/null; then
    systemd-inhibit --what=sleep:idle --who=watch-downloads --why="Esperando downloads" \
        tail --pid=$$ -f /dev/null >/dev/null 2>&1 &
    INHIBITOR=$!
fi

log "Observando $FOLDER: $COUNT download(s) incompleto(s). Ao terminar: $LABEL."
wait_downloads
release_lock
[[ $ACTION == nothing ]] || run_action
