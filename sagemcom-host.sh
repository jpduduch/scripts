#!/usr/bin/env bash
#
# sagemcom-host.sh - sets up the Sunshine host's side of a dedicated Wi-Fi
# link to the HTPC: the host is cabled to the Sagemcom F@st 3890 (an access
# point with no internet of its own), the HTPC joins the Sagemcom's 5 GHz
# network, and the host shares its own internet (Wi-Fi to the ISP router)
# with the HTPC. Linux (NetworkManager + firewalld); Fedora.
#
#   1. A NetworkManager profile "sagemcom" on the Ethernet port: static
#      192.168.0.2/24, never the default route (internet stays on Wi-Fi), no
#      IPv6, firewalld zone "trusted" (so Sunshine is reachable from the HTPC),
#      autoconnect priority 10 (beats the stock DHCP profile).
#   2. IPv4 forwarding on, kept across reboots (/etc/sysctl.d).
#   3. A firewalld policy "htpc-out": traffic from the trusted zone to the
#      Wi-Fi's zone is accepted and masqueraded (NAT), so the HTPC, with
#      192.168.0.2 as its gateway, reaches the internet.
#
#   Safe to re-run. --undo removes all three. Interfaces are found by type
#   (first Ethernet, first Wi-Fi); --eth / --wifi override that.
#   See docs/moonlight-sagemcom.md for the whole setup.
#
# Usage: sudo sagemcom-host.sh [--eth IF] [--wifi IF] [--undo]

set -euo pipefail

CON=sagemcom
ADDR=192.168.0.2/24
POLICY=htpc-out
SYSCTL_FILE=/etc/sysctl.d/90-htpc-forward.conf

usage() {
    cat <<EOF
Uso: sudo sagemcom-host.sh [--eth IF] [--wifi IF] [--undo]

Prepara o PC host para o link dedicado com o HTPC via Sagemcom:
IP fixo $ADDR no cabo (sem rota padrão), encaminhamento IPv4 e NAT
do cabo para o Wi-Fi, para o HTPC ter internet através do host.

  --eth IF    placa de rede com cabo (padrão: a primeira Ethernet)
  --wifi IF   placa Wi-Fi com internet (padrão: a primeira Wi-Fi)
  --undo      desfaz tudo: perfil "$CON", $SYSCTL_FILE e a política "$POLICY"
  -h, --help  mostra esta ajuda
EOF
}

die() { echo "Erro: $*" >&2; exit 1; }

ETH= WIFI= UNDO=0
while [ $# -gt 0 ]; do
    case "$1" in
        --eth)  [ $# -ge 2 ] || die "--eth precisa de uma interface"; ETH=$2; shift 2 ;;
        --wifi) [ $# -ge 2 ] || die "--wifi precisa de uma interface"; WIFI=$2; shift 2 ;;
        --undo) UNDO=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "rode com sudo."
command -v nmcli >/dev/null || die "nmcli não encontrado (NetworkManager)."
command -v firewall-cmd >/dev/null || die "firewall-cmd não encontrado (firewalld)."

if [ "$UNDO" -eq 1 ]; then
    nmcli -t -f NAME con show | grep -qx "$CON" && nmcli con delete "$CON"
    rm -f "$SYSCTL_FILE"
    if firewall-cmd --permanent --get-policies | tr ' ' '\n' | grep -qx "$POLICY"; then
        firewall-cmd --permanent --delete-policy "$POLICY"
        firewall-cmd --reload
    fi
    # Forwarding is left on until the next reboot: other services (libvirt,
    # containers) may rely on it.
    echo "Desfeito. O encaminhamento IPv4 volta ao padrão no próximo boot."
    exit 0
fi

first_dev() { nmcli -t -f DEVICE,TYPE dev | awk -F: -v t="$1" '$2==t {print $1; exit}'; }
[ -n "$ETH" ]  || ETH=$(first_dev ethernet)
[ -n "$WIFI" ] || WIFI=$(first_dev wifi)
[ -n "$ETH" ]  || die "nenhuma placa Ethernet encontrada (use --eth)."
[ -n "$WIFI" ] || die "nenhuma placa Wi-Fi encontrada (use --wifi)."
echo "Cabo: $ETH   Wi-Fi: $WIFI"

# 1. Static address on the cable, never the default route.
if nmcli -t -f NAME con show | grep -qx "$CON"; then
    nmcli con modify "$CON" connection.interface-name "$ETH"
else
    nmcli con add type ethernet ifname "$ETH" con-name "$CON" >/dev/null
fi
nmcli con modify "$CON" \
    ipv4.method manual ipv4.addresses "$ADDR" ipv4.gateway "" ipv4.never-default yes \
    ipv6.method disabled connection.zone trusted \
    connection.autoconnect yes connection.autoconnect-priority 10
echo "Perfil \"$CON\" pronto ($ADDR em $ETH, zona trusted)."

# 2. Forwarding, now and after reboots.
echo 'net.ipv4.ip_forward = 1' > "$SYSCTL_FILE"
sysctl -q -p "$SYSCTL_FILE"
echo "Encaminhamento IPv4 ligado."

# 3. NAT from the cable (trusted) out through the Wi-Fi's zone.
WZONE=$(firewall-cmd --get-zone-of-interface="$WIFI" 2>/dev/null || firewall-cmd --get-default-zone)
if ! firewall-cmd --permanent --get-policies | tr ' ' '\n' | grep -qx "$POLICY"; then
    firewall-cmd --permanent --new-policy "$POLICY" >/dev/null
fi
firewall-cmd -q --permanent --policy "$POLICY" --add-ingress-zone trusted
firewall-cmd -q --permanent --policy "$POLICY" --add-egress-zone "$WZONE"
firewall-cmd -q --permanent --policy "$POLICY" --set-target ACCEPT
firewall-cmd -q --permanent --policy "$POLICY" --add-masquerade
firewall-cmd -q --reload
echo "NAT ligado: trusted -> $WZONE (política \"$POLICY\")."

if [ "$(cat "/sys/class/net/$ETH/carrier" 2>/dev/null)" = 1 ]; then
    nmcli con up "$CON" >/dev/null && echo "Perfil \"$CON\" ativo."
else
    echo "Ligue o cabo do Sagemcom em $ETH e rode: nmcli con up $CON"
fi
echo "Teste: ping -c 5 192.168.0.1"
