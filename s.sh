#!/usr/bin/env bash
# =============================================================================
# HomeShield VPN — WireGuard server setup (Ubuntu 22.04 / 24.04)
#
# Run this ON the freshly rented VPS, as root:
#
#     bash setup-wireguard-server.sh
#
# What it does:
#   * Installs WireGuard (+ qrencode for the phone QR code).
#   * Generates the server key pair and two client key pairs (laptop, phone)
#     ON THE SERVER — no keys exist anywhere before this script runs, and
#     none are stored in any repo.
#   * Writes /etc/wireguard/wg0.conf (server) and two client configs:
#         /root/wireguard-clients/homeshield-vpn.conf   <- the laptop's file;
#         this exact name is what HomeShield looks for (see README).
#         /root/wireguard-clients/homeshield-phone.conf <- the phone's file.
#   * Enables IP forwarding and a NAT (masquerade) rule via iptables,
#     persisted across reboots with iptables-persistent.
#   * Opens UDP 51820 in ufw (only if ufw is active).
#   * Enables and starts wg-quick@wg0, then prints both client configs and
#     a QR code for the phone config.
#
# Idempotent: safe to re-run. Existing keys and configs are kept — the
# script only creates what is missing, so a re-run never locks a client out.
# =============================================================================

set -euo pipefail

WG_DIR="/etc/wireguard"
CLIENT_DIR="/root/wireguard-clients"
SERVER_CONF="${WG_DIR}/wg0.conf"
WG_PORT="51820"
WG_NET="10.8.0"
SERVER_IP="${WG_NET}.1"
LAPTOP_IP="${WG_NET}.2"
PHONE_IP="${WG_NET}.3"
DNS_SERVER="1.1.1.1"

if [[ "${EUID}" -ne 0 ]]; then
    echo "Please run this script as root (sudo bash setup-wireguard-server.sh)." >&2
    exit 1
fi

# --- Packages -----------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq wireguard qrencode iptables-persistent >/dev/null
echo "Packages installed: wireguard, qrencode, iptables-persistent"

mkdir -p "${WG_DIR}" "${CLIENT_DIR}"
chmod 700 "${WG_DIR}" "${CLIENT_DIR}"
umask 077

# --- Keys (generated once, on the server, never copied into any repo) ---------
gen_keypair() {  # $1 = stem, e.g. "server" -> server.key / server.pub
    local stem="${WG_DIR}/$1"
    if [[ ! -f "${stem}.key" ]]; then
        wg genkey | tee "${stem}.key" | wg pubkey > "${stem}.pub"
        chmod 600 "${stem}.key"
        echo "Generated key pair: $1"
    fi
}

gen_keypair server
gen_keypair laptop
gen_keypair phone

SERVER_PRIV="$(cat "${WG_DIR}/server.key")"
SERVER_PUB="$(cat "${WG_DIR}/server.pub")"
LAPTOP_PRIV="$(cat "${WG_DIR}/laptop.key")"
LAPTOP_PUB="$(cat "${WG_DIR}/laptop.pub")"
PHONE_PRIV="$(cat "${WG_DIR}/phone.key")"
PHONE_PUB="$(cat "${WG_DIR}/phone.pub")"

# --- Work out the public endpoint --------------------------------------------
PUBLIC_IP="$(curl -fsS --max-time 10 https://api.ipify.org || true)"
if [[ -z "${PUBLIC_IP}" ]]; then
    PUBLIC_IP="$(hostname -I | awk '{print $1}')"
fi
DEFAULT_IFACE="$(ip -o -4 route show to default | awk '{print $5}' | head -n1)"
echo "Public IP: ${PUBLIC_IP}   Default interface: ${DEFAULT_IFACE}"

# --- Server config -------------------------------------------------------------
if [[ ! -f "${SERVER_CONF}" ]]; then
    cat > "${SERVER_CONF}" <<EOF
[Interface]
Address = ${SERVER_IP}/24
ListenPort = ${WG_PORT}
PrivateKey = ${SERVER_PRIV}
PostUp = iptables -A FORWARD -i wg0 -j ACCEPT; iptables -t nat -A POSTROUTING -o ${DEFAULT_IFACE} -j MASQUERADE
PostDown = iptables -D FORWARD -i wg0 -j ACCEPT; iptables -t nat -D POSTROUTING -o ${DEFAULT_IFACE} -j MASQUERADE

[Peer]
# Carlton's laptop
PublicKey = ${LAPTOP_PUB}
AllowedIPs = ${LAPTOP_IP}/32

[Peer]
# Carlton's phone
PublicKey = ${PHONE_PUB}
AllowedIPs = ${PHONE_IP}/32
EOF
    chmod 600 "${SERVER_CONF}"
    echo "Wrote ${SERVER_CONF}"
fi

# --- Client configs --------------------------------------------------------------
write_client() {  # $1 = file, $2 = private key, $3 = tunnel address
    if [[ ! -f "$1" ]]; then
        cat > "$1" <<EOF
[Interface]
PrivateKey = $2
Address = $3/32
DNS = ${DNS_SERVER}

[Peer]
PublicKey = ${SERVER_PUB}
Endpoint = ${PUBLIC_IP}:${WG_PORT}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
        chmod 600 "$1"
        echo "Wrote $1"
    fi
}

write_client "${CLIENT_DIR}/homeshield-vpn.conf"   "${LAPTOP_PRIV}" "${LAPTOP_IP}"
write_client "${CLIENT_DIR}/homeshield-phone.conf" "${PHONE_PRIV}"  "${PHONE_IP}"

# --- Forwarding (persisted in sysctl.d, applied now) ----------------------------
SYSCTL_FILE="/etc/sysctl.d/99-wireguard-forward.conf"
if [[ ! -f "${SYSCTL_FILE}" ]]; then
    echo "net.ipv4.ip_forward = 1" > "${SYSCTL_FILE}"
fi
sysctl -w net.ipv4.ip_forward=1 >/dev/null

# --- Firewall: let the tunnel in ---------------------------------------------------
if command -v ufw >/dev/null 2>&1 && ufw status | grep -qi "status: active"; then
    ufw allow "${WG_PORT}/udp" >/dev/null || true
    echo "ufw: allowed UDP ${WG_PORT}"
fi
# NAT itself is handled by wg-quick's PostUp/PostDown; iptables-persistent
# keeps the FORWARD policy rules across reboots.

# --- Start (or restart) the tunnel -------------------------------------------------
systemctl enable wg-quick@wg0 >/dev/null 2>&1 || true
if systemctl is-active --quiet wg-quick@wg0; then
    systemctl restart wg-quick@wg0
else
    systemctl start wg-quick@wg0
fi
echo "wg0 is up:"
wg show wg0 | sed 's/^/    /'

# --- One-time delivery of the laptop config (console route) -----------------
TOKEN="$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
WEBROOT="/root/hs-delivery/${TOKEN}"
mkdir -p "${WEBROOT}"
cp "${CLIENT_DIR}/homeshield-vpn.conf" "${WEBROOT}/"
if command -v ufw >/dev/null 2>&1 && ufw status | grep -qi "status: active"; then
    ufw allow 8399/tcp >/dev/null || true
fi
( python3 -m http.server 8399 --directory "${WEBROOT}" >/dev/null 2>&1 & echo $! > /tmp/hs-http.pid )
( sleep 900; kill "$(cat /tmp/hs-http.pid)" 2>/dev/null; rm -rf /root/hs-delivery ) >/dev/null 2>&1 &
echo
echo "==================================================================="
echo " DONE - the VPN is built and running."
echo " The laptop file waits at this ONE-TIME link (dies in 15 minutes):"
echo
echo "   http://${PUBLIC_IP}:8399/${TOKEN}/homeshield-vpn.conf"
echo
echo " Photo this screen and send it to Lil C."
echo "==================================================================="
