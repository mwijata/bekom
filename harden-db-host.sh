#!/usr/bin/env bash
# Host hardening of the DATABASE server (vm-db). Run on vm-db, ideally before the
# hardened stack is deployed (step 4 restarts Docker):
#
#   sudo ./harden-db-host.sh                    # SSH still accepts passwords
#   sudo ./harden-db-host.sh --ssh-keys-only    # also disable SSH passwords (needs a key in ~/.ssh/authorized_keys)
#
# 1. SSH: no root login, 3 auth tries, 30 s to log in, no X11/agent/TCP forwarding, idle sessions closed
# 2. ufw: SSH rate-limited (more than 6 new connections in 30 s from one address are dropped)
# 3. sysctl: no ICMP redirects / source routing, SYN cookies, martian packets logged,
#    kernel pointers and dmesg hidden from users, no core dumps of setuid programs
# 4. Docker daemon: no-new-privileges for all containers, log rotation (logs cannot fill the disk)
# 5. automatic security updates (unattended-upgrades)
# Idempotent: safe to re-run. Verify with: sudo ./test-db-hardening.sh
set -euo pipefail

KEYS_ONLY=0
case "${1:-}" in
    "") ;;
    --ssh-keys-only) KEYS_ONLY=1 ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
esac
[[ $EUID -eq 0 ]] || { echo "Run as root (sudo)." >&2; exit 1; }

step() { printf '\033[36m==> %s\033[0m\n' "$*"; }
die()  { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- 1. SSH
step "SSH daemon hardening"
SSHD_DROPIN=/etc/ssh/sshd_config.d/10-bekom-hardening.conf
if (( KEYS_ONLY )); then
    admin="${SUDO_USER:-}"
    home="$(getent passwd "$admin" | cut -d: -f6)"
    [[ -n "$admin" && -s "$home/.ssh/authorized_keys" ]] \
        || die "--ssh-keys-only: no SSH key in ~${admin}/.ssh/authorized_keys, you would lock yourself out. Run ssh-copy-id first."
fi
{
    echo "# bekom: database server hardening (first value wins, so this file overrides 50-cloud-init.conf)"
    echo "PermitRootLogin no"
    echo "MaxAuthTries 3"
    echo "LoginGraceTime 30"
    echo "PermitEmptyPasswords no"
    echo "X11Forwarding no"
    echo "AllowTcpForwarding no"
    echo "AllowAgentForwarding no"
    echo "ClientAliveInterval 300"
    echo "ClientAliveCountMax 2"
    if (( KEYS_ONLY )); then
        echo "PasswordAuthentication no"
        echo "KbdInteractiveAuthentication no"
    fi
} > "$SSHD_DROPIN.new"
chmod 644 "$SSHD_DROPIN.new"
mv "$SSHD_DROPIN.new" "$SSHD_DROPIN"
mkdir -p /run/sshd
if ! sshd -t; then
    rm -f "$SSHD_DROPIN"
    die "sshd configuration test failed, hardening drop-in removed"
fi
systemctl try-reload-or-restart ssh.service
sshd -T 2>/dev/null | grep -E '^(permitrootlogin|maxauthtries|logingracetime|x11forwarding|allowtcpforwarding|passwordauthentication) ' | sed 's/^/   /'

# ---------------------------------------------------------------- 2. firewall
step "ufw: rate-limit SSH"
command -v ufw >/dev/null 2>&1 || die "ufw not installed (run setup-node.sh first)"
ufw limit 22/tcp comment 'SSH (rate-limited)' >/dev/null      # replaces "allow 22/tcp"
ufw logging low >/dev/null
ufw status | grep -E '^(Status|22/tcp )' | sed 's/^/   /'

# ---------------------------------------------------------------- 3. sysctl
step "Kernel / network sysctls"
cat > /etc/sysctl.d/60-bekom-hardening.conf <<'EOF'
# bekom: database server hardening (net.ipv4.ip_forward is left alone, Docker needs it)
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.tcp_syncookies = 1
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
fs.suid_dumpable = 0
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
EOF
# Two boot-time services overwrite these values after systemd-sysctl has applied them:
#  - ufw applies /etc/ufw/sysctl.conf on start, which sets log_martians=0
#  - apport (Ubuntu crash reporter) sets fs.suid_dumpable=2 on start
if [[ -f /etc/ufw/sysctl.conf ]]; then
    sed -i -E 's|^(net/ipv4/conf/(all\|default)/log_martians)=.*|\1=1|' /etc/ufw/sysctl.conf
fi
if systemctl list-unit-files apport.service >/dev/null 2>&1; then
    systemctl disable --now apport.service >/dev/null 2>&1 || true
    [[ -f /etc/default/apport ]] && sed -i 's/^enabled=1/enabled=0/' /etc/default/apport
    echo "   apport (crash reporter) disabled: core dumps of setuid programs stay off"
fi
sysctl -e -q -p /etc/sysctl.d/60-bekom-hardening.conf   # -e: skip keys this kernel lacks (e.g. IPv6 off)
echo "   applied $(grep -c '=' /etc/sysctl.d/60-bekom-hardening.conf) settings from /etc/sysctl.d/60-bekom-hardening.conf (persist across reboots)"

# ---------------------------------------------------------------- 4. Docker daemon
step "Docker daemon: no-new-privileges + log rotation"
DAEMON_JSON=/etc/docker/daemon.json
mkdir -p /etc/docker
python3 - "$DAEMON_JSON" <<'PY' > "$DAEMON_JSON.new"
import json, os, sys
path = sys.argv[1]
cfg = {}
if os.path.exists(path) and os.path.getsize(path) > 0:
    with open(path) as fh:
        cfg = json.load(fh)
cfg["no-new-privileges"] = True
cfg["log-driver"] = "json-file"
cfg.setdefault("log-opts", {}).update({"max-size": "10m", "max-file": "3"})
print(json.dumps(cfg, indent=2))
PY
if cmp -s "$DAEMON_JSON.new" "$DAEMON_JSON" 2>/dev/null; then
    rm -f "$DAEMON_JSON.new"
    echo "   already configured"
else
    dockerd --validate --config-file "$DAEMON_JSON.new" >/dev/null \
        || { rm -f "$DAEMON_JSON.new"; die "new daemon.json is invalid"; }
    [[ -f "$DAEMON_JSON" ]] && cp -p "$DAEMON_JSON" "$DAEMON_JSON.bak"
    mv "$DAEMON_JSON.new" "$DAEMON_JSON"
    echo "   restarting Docker (a running db container restarts; swarm reconnects by itself)"
    systemctl restart docker
    for _ in $(seq 30); do docker info >/dev/null 2>&1 && break; sleep 1; done
fi
sed 's/^/   /' "$DAEMON_JSON"

# ---------------------------------------------------------------- 5. updates
step "Automatic security updates"
export DEBIAN_FRONTEND=noninteractive
dpkg -s unattended-upgrades >/dev/null 2>&1 || apt-get install -y -qq unattended-upgrades >/dev/null
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
systemctl enable --now unattended-upgrades.service >/dev/null 2>&1 || true
echo "   unattended-upgrades: $(systemctl is-enabled unattended-upgrades.service 2>/dev/null || echo unknown)"

# ---------------------------------------------------------------- summary
step "Listening TCP ports on vm-db (PostgreSQL is not published on the host)"
ss -tlnH | awk '{print "   " $4}' | sort -u
echo
echo "Done. Verify with: sudo ./test-db-hardening.sh"
