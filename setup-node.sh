#!/usr/bin/env bash
# Prepares one Ubuntu VM as a bekom swarm node: installs Docker Engine and
# opens the Docker Swarm ports only towards the other VM (ufw).
#
#   sudo ./setup-node.sh --role app --peer <IP of vm-db>    # on vm-app (swarm manager)
#   sudo ./setup-node.sh --role db  --peer <IP of vm-app>   # on vm-db  (swarm worker)
#
# Ports opened (only from --peer):
#   2377/tcp  swarm management   (manager only, i.e. role=app)
#   7946/tcp+udp  node discovery
#   4789/udp  overlay network data (VXLAN)
# Plus 22/tcp (SSH) on both nodes and the web ports on the app node
# (8443/tcp HTTPS with TLS 1.3, 8080/tcp HTTP that only redirects to HTTPS).
# On the app node telnet (23/tcp) is explicitly dropped and every attempt is logged
# with the prefix "[UFW BLOCK]" (journalctl -k, /var/log/ufw.log).
# Safe to re-run: existing ufw rules are skipped.
set -euo pipefail

ROLE=""
PEER=""
WEB_PORT=8080
HTTPS_PORT=8443
NEW_HOSTNAME=""

usage() {
    sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'
    echo "Options: --role app|db  --peer IP  [--web-port 8080]  [--https-port 8443]  [--hostname NAME]"
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --role)     ROLE="${2:-}"; shift 2 ;;
        --peer)     PEER="${2:-}"; shift 2 ;;
        --web-port) WEB_PORT="${2:-}"; shift 2 ;;
        --https-port) HTTPS_PORT="${2:-}"; shift 2 ;;
        --hostname) NEW_HOSTNAME="${2:-}"; shift 2 ;;
        -h|--help)  usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

[[ $EUID -eq 0 ]] || { echo "Run as root (sudo)." >&2; exit 1; }
[[ "$ROLE" == "app" || "$ROLE" == "db" ]] || { echo "--role must be 'app' or 'db'" >&2; usage; }
[[ "$PEER" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { echo "--peer must be an IPv4 address" >&2; usage; }
for p in "$WEB_PORT" "$HTTPS_PORT"; do
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 )) || { echo "Invalid port: $p" >&2; exit 1; }
done

step() { printf '\033[36m==> %s\033[0m\n' "$*"; }

if [[ -n "$NEW_HOSTNAME" ]]; then
    step "Setting hostname to $NEW_HOSTNAME"
    hostnamectl set-hostname "$NEW_HOSTNAME"
fi

# ---------------------------------------------------------------- Docker
if ! command -v docker >/dev/null 2>&1; then
    step "Installing Docker Engine (Ubuntu package docker.io)"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq docker.io curl ufw python3
fi
systemctl enable --now docker >/dev/null
docker info --format 'Docker {{.ServerVersion}} is running'

# ---------------------------------------------------------------- firewall
step "Configuring ufw (default deny incoming)"
command -v ufw >/dev/null 2>&1 || apt-get install -y -qq ufw
ufw --force default deny incoming >/dev/null
ufw --force default allow outgoing >/dev/null
ufw logging low >/dev/null
ufw allow 22/tcp comment 'SSH' >/dev/null

if [[ "$ROLE" == "app" ]]; then
    # Remote access block: telnet would already fall under "default deny", but an explicit
    # rule documents the requirement and logs each attempt (DROP = the client just times out).
    ufw deny log 23/tcp comment 'telnet blocked (remote access)' >/dev/null
    ufw allow from "$PEER" to any port 2377 proto tcp comment 'swarm mgmt from vm-db' >/dev/null
    ufw allow "$WEB_PORT"/tcp comment 'bekom http (redirect to https)' >/dev/null
    ufw allow "$HTTPS_PORT"/tcp comment 'bekom https (TLS 1.3)' >/dev/null
fi
ufw allow from "$PEER" to any port 7946 proto tcp comment 'swarm gossip' >/dev/null
ufw allow from "$PEER" to any port 7946 proto udp comment 'swarm gossip' >/dev/null
ufw allow from "$PEER" to any port 4789 proto udp comment 'swarm overlay (VXLAN)' >/dev/null
ufw --force enable >/dev/null
ufw status numbered

# ---------------------------------------------------------------- next steps
MY_IP=$(ip -4 route get "$PEER" 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')
echo
step "Node ready ($(hostname), $MY_IP)"
if [[ "$ROLE" == "app" ]]; then
    cat <<EOF
Next on THIS node (vm-app):
  sudo docker swarm init --advertise-addr $MY_IP
  sudo docker swarm join-token worker     # copy the printed 'docker swarm join ...' command
Then run that join command with sudo on vm-db.
EOF
else
    cat <<EOF
Next on THIS node (vm-db): paste the join command printed on vm-app, e.g.
  sudo docker swarm join --token SWMTKN-... $PEER:2377
EOF
fi
