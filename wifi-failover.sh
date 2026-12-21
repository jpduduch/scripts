#!/usr/bin/env bash
#
# wifi-failover.sh - keeps the HTPC online when the Sunshine host is off.
# The HTPC's Wi-Fi normally joins the Sagemcom (PRIMARY), a network with no
# internet of its own: the host, cabled to it, is the gateway. With the host
# off that network is a dead end, so this switches the Wi-Fi to the ISP
# router (FALLBACK), and back once the host is up again.
# Linux (NetworkManager, systemd); Fedora. Companion of sagemcom-host.sh;
# see docs/moonlight-sagemcom.md.
#
#   1. On PRIMARY: the host's cable address (HOST_IP) is pinged every
#      INTERVAL seconds. After MAX_FAILS misses in a row, FALLBACK is brought
#      up. If the Sagemcom itself disappears, NetworkManager falls back on its
#      own (both profiles autoconnect; PRIMARY has the higher priority).
#   2. On FALLBACK: the host is looked for on the ISP router's network by its
#      mDNS name (HOST_NAME, e.g. outerheaven.local), since its Wi-Fi is there
#      too. Once it answers, PRIMARY is brought up again.
#   3. Flapping guard: if PRIMARY fails again within STABLE seconds of being
#      brought back, the next try waits twice as long (60 s, 120 s ... up to
#      30 min). A PRIMARY that stays up for STABLE seconds resets the wait.
#
#   --install copies the script to /usr/local/sbin and enables a systemd
#   service (sudo). --uninstall removes both. --run is what the service runs;
#   it can be run in a terminal to watch it. Settings come from the
#   environment (see --help); --install writes them into the unit.
#   --sagemcom / --telenor switch by hand. The service still applies its
#   rules afterwards: with the host off, the Sagemcom gives way to the ISP
#   router again after MAX_FAILS misses; with the host on, the ISP router
#   gives way to the Sagemcom at the next check.
#
# Usage: wifi-failover.sh [--run | --install | --uninstall | --status |
#                          --sagemcom | --telenor]

set -euo pipefail

PRIMARY=${PRIMARY:-Outer Heaven 5G}
FALLBACK=${FALLBACK:-TN-UZ7383}
IFACE=${IFACE:-wlo1}
HOST_IP=${HOST_IP:-192.168.0.2}
HOST_NAME=${HOST_NAME:-outerheaven.local}
INTERVAL=${INTERVAL:-5}
MAX_FAILS=${MAX_FAILS:-3}
STABLE=${STABLE:-300}

UNIT=wifi-failover.service
UNIT_FILE=/etc/systemd/system/$UNIT
BIN=/usr/local/sbin/wifi-failover.sh

usage() {
    cat <<EOF
Uso: wifi-failover.sh [--run | --install | --uninstall | --status |
                         --sagemcom | --telenor]

Troca o Wi-Fi do HTPC para "$FALLBACK" quando o host ($HOST_IP) não responde
em "$PRIMARY", e volta quando o host aparece de novo ($HOST_NAME).

  --run        roda o monitor em primeiro plano (o que o serviço executa)
  --install    instala em $BIN e liga o serviço $UNIT (sudo)
  --uninstall  desliga e remove o serviço e o script instalado (sudo)
  --status     mostra o estado do serviço e as últimas mensagens
  --sagemcom   troca agora para "$PRIMARY" e testa o host
  --telenor    troca agora para "$FALLBACK"

Ajustes por variável de ambiente (valor atual):
  PRIMARY="$PRIMARY"  FALLBACK="$FALLBACK"  IFACE=$IFACE
  HOST_IP=$HOST_IP  HOST_NAME=$HOST_NAME
  INTERVAL=$INTERVAL (s)  MAX_FAILS=$MAX_FAILS  STABLE=$STABLE (s)
EOF
}

die() { echo "Erro: $*" >&2; exit 1; }
log() { echo "$(date '+%F %T') $*"; }

active_con() {
    nmcli -t -f NAME,DEVICE con show --active | awk -F: -v d="$IFACE" '$NF==d {sub(":" d "$", ""); print; exit}'
}

host_on_fallback() {
    # mDNS gives the host's address on the ISP router's network.
    local ip
    ip=$(getent ahostsv4 "$HOST_NAME" 2>/dev/null | awk 'NR==1 {print $1}') || true
    [ -n "$ip" ] && ping -c 1 -W 1 -I "$IFACE" "$ip" >/dev/null 2>&1
}

bring_up() {
    log "Ativando \"$1\": $2"
    nmcli --wait 30 con up "$1" >/dev/null 2>&1 || log "Falhou ao ativar \"$1\"."
}

switch_to() {
    # $1: profile; $2: "check" to test the host afterwards.
    nmcli -t -f NAME con show | grep -qxF "$1" || die "perfil \"$1\" não existe."
    if [ "$(active_con)" = "$1" ]; then
        echo "Já está em \"$1\"."
    else
        echo "Trocando para \"$1\"..."
        nmcli --wait 30 con up "$1" >/dev/null || die "não consegui ativar \"$1\"."
        echo "Conectado em \"$1\"."
    fi
    [ "${2:-}" = check ] || return 0
    local i
    for i in 1 2 3; do
        if ping -c 1 -W 1 -I "$IFACE" "$HOST_IP" >/dev/null 2>&1; then
            echo "Host ($HOST_IP) respondendo."
            return 0
        fi
        sleep 1
    done
    echo "Aviso: o host ($HOST_IP) não responde. Sem ele, esta rede não tem internet." >&2
    if systemctl is-active --quiet "$UNIT" 2>/dev/null; then
        echo "O serviço $UNIT volta para \"$FALLBACK\" em uns $((INTERVAL * MAX_FAILS))s." >&2
    fi
    return 1
}

run() {
    command -v nmcli >/dev/null || die "nmcli não encontrado (NetworkManager)."
    log "Monitorando $IFACE: \"$PRIMARY\" (host $HOST_IP) <-> \"$FALLBACK\" (host $HOST_NAME)."
    local fails=0 backoff=0 next_try=0 primary_since=0 prev= now cur
    while true; do
        now=$(date +%s)
        cur=$(active_con)
        if [ "$cur" = "$PRIMARY" ] && [ "$prev" != "$PRIMARY" ]; then
            primary_since=$now
            fails=0
        fi
        case "$cur" in
            "$PRIMARY")
                if ping -c 1 -W 1 -I "$IFACE" "$HOST_IP" >/dev/null 2>&1; then
                    fails=0
                    if [ "$backoff" -ne 0 ] && [ $((now - primary_since)) -ge "$STABLE" ]; then
                        backoff=0
                    fi
                else
                    fails=$((fails + 1))
                    if [ "$fails" -ge "$MAX_FAILS" ]; then
                        if [ $((now - primary_since)) -lt "$STABLE" ]; then
                            if [ "$backoff" -eq 0 ]; then backoff=60; else backoff=$((backoff * 2)); fi
                            [ "$backoff" -le 1800 ] || backoff=1800
                        fi
                        next_try=$((now + backoff))
                        bring_up "$FALLBACK" "host sem resposta ($fails tentativas)."
                        [ "$backoff" -eq 0 ] || log "Próxima volta para \"$PRIMARY\" em ${backoff}s, no mínimo."
                        fails=0
                    fi
                fi
                ;;
            "$FALLBACK")
                if [ "$now" -ge "$next_try" ] && host_on_fallback; then
                    bring_up "$PRIMARY" "host respondeu como $HOST_NAME."
                fi
                ;;
        esac
        prev=$cur
        sleep "$INTERVAL"
    done
}

do_install() {
    [ "$(id -u)" -eq 0 ] || die "rode com sudo."
    nmcli -t -f NAME con show | grep -qxF "$PRIMARY"  || die "perfil \"$PRIMARY\" não existe."
    nmcli -t -f NAME con show | grep -qxF "$FALLBACK" || die "perfil \"$FALLBACK\" não existe."
    install -m 0755 "$0" "$BIN"
    cat > "$UNIT_FILE" <<EOF
[Unit]
Description=Troca o Wi-Fi do HTPC entre o Sagemcom e a Telenor conforme o host
After=NetworkManager.service
Wants=NetworkManager.service

[Service]
Environment="PRIMARY=$PRIMARY" "FALLBACK=$FALLBACK" "IFACE=$IFACE"
Environment="HOST_IP=$HOST_IP" "HOST_NAME=$HOST_NAME"
Environment="INTERVAL=$INTERVAL" "MAX_FAILS=$MAX_FAILS" "STABLE=$STABLE"
ExecStart=$BIN --run
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now "$UNIT"
    echo "Serviço $UNIT ligado. Acompanhe com: journalctl -fu $UNIT"
}

do_uninstall() {
    [ "$(id -u)" -eq 0 ] || die "rode com sudo."
    systemctl disable --now "$UNIT" 2>/dev/null || true
    rm -f "$UNIT_FILE" "$BIN"
    systemctl daemon-reload
    echo "Serviço $UNIT removido."
}

case "${1:-}" in
    --run) run ;;
    --install) do_install ;;
    --uninstall) do_uninstall ;;
    --status) systemctl status --no-pager "$UNIT" || true; journalctl -u "$UNIT" -n 20 --no-pager ;;
    --sagemcom) switch_to "$PRIMARY" check ;;
    --telenor) switch_to "$FALLBACK" ;;
    -h|--help|'') usage ;;
    *) usage >&2; exit 2 ;;
esac
