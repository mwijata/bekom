#!/usr/bin/env bash
# Verifies the hardening of the database server. Run on vm-db:
#
#   sudo ./test-db-hardening.sh
#
# Host: SSH, ufw, sysctls, Docker daemon. Container: non-root, read-only, no capabilities,
# no-new-privileges, port not published. PostgreSQL: TLS 1.3, pg_hba, roles, live app
# connections, refused connections in the log. Connections FROM the app are tested on vm-app
# by test-firewall.sh (section 0e).
set -uo pipefail
STACK="${1:-bekom}"
[[ $EUID -eq 0 ]] || { echo "Run as root (sudo)." >&2; exit 1; }

PASS=0; FAIL=0
section() { printf '\n\033[36m%s\033[0m\n' "$*"; }
check() {   # check NAME expected got
    if [[ "$2" == "$3" ]]; then printf '  \033[32mPASS\033[0m  %-46s expected %-14s got %s\n' "$1" "$2" "$3"; ((PASS++))
    else printf '  \033[31mFAIL\033[0m  %-46s expected %-14s got %s\n' "$1" "$2" "$3"; ((FAIL++)); fi
}

section "1) SSH"
mkdir -p /run/sshd
sshd_t=$(sshd -T 2>/dev/null)
opt() { awk -v k="$1" '$1 == k {print $2; exit}' <<<"$sshd_t"; }
check "PermitRootLogin" "no" "$(opt permitrootlogin)"
check "MaxAuthTries" "3" "$(opt maxauthtries)"
check "LoginGraceTime (s)" "30" "$(opt logingracetime)"
check "X11Forwarding" "no" "$(opt x11forwarding)"
check "AllowTcpForwarding" "no" "$(opt allowtcpforwarding)"
echo "        PasswordAuthentication: $(opt passwordauthentication)"

section "2) Firewall (ufw)"
ufw_v=$(ufw status verbose)
check "ufw active" "yes" "$(grep -q '^Status: active' <<<"$ufw_v" && echo yes || echo no)"
check "default policy for incoming" "deny" "$(sed -n 's/^Default: \([a-z]*\) (incoming).*/\1/p' <<<"$ufw_v")"
check "SSH rate-limited" "LIMIT" "$(awk '$1 == "22/tcp" {print $2; exit}' <<<"$ufw_v")"
check "no ufw rule opens 5432" "none" "$(grep -q '^5432' <<<"$ufw_v" && echo present || echo none)"

section "3) Kernel / network sysctls"
for kv in net.ipv4.conf.all.accept_redirects=0 net.ipv4.conf.all.send_redirects=0 \
          net.ipv4.conf.all.accept_source_route=0 net.ipv4.conf.all.log_martians=1 \
          net.ipv4.tcp_syncookies=1 kernel.kptr_restrict=2 kernel.dmesg_restrict=1 fs.suid_dumpable=0; do
    check "${kv%%=*}" "${kv#*=}" "$(sysctl -n "${kv%%=*}" 2>/dev/null)"
done

section "4) Docker daemon"
check "daemon.json no-new-privileges" "true" \
    "$(python3 -c 'import json; print(str(json.load(open("/etc/docker/daemon.json")).get("no-new-privileges", False)).lower())' 2>/dev/null)"
check "container log rotation (max-size)" "10m" \
    "$(python3 -c 'import json; print(json.load(open("/etc/docker/daemon.json"))["log-opts"]["max-size"])' 2>/dev/null)"
check "unattended-upgrades enabled" "enabled" "$(systemctl is-enabled unattended-upgrades.service 2>/dev/null)"

CID=$(docker ps -q --filter "name=${STACK}_db" --filter status=running | head -1)
if [[ -z "$CID" ]]; then
    printf '\n\033[31mNo running %s_db container on this host - is the stack deployed?\033[0m\n' "$STACK"
    printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"; exit 1
fi

section "5) Database container"
status=$(docker exec "$CID" cat /proc/1/status)
check "runs as uid" "70" "$(docker exec "$CID" id -u)"
check "read-only root filesystem" "true" "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$CID")"
check "write to /etc is denied" "denied" "$(docker exec "$CID" sh -c 'touch /etc/probe' >/dev/null 2>&1 && echo allowed || echo denied)"
check "dropped capabilities" "[ALL]" "$(docker inspect -f '{{.HostConfig.CapDrop}}' "$CID")"
check "effective capabilities" "0000000000000000" "$(awk '/^CapEff/ {print $2}' <<<"$status")"
check "NoNewPrivs" "1" "$(awk '/^NoNewPrivs/ {print $2}' <<<"$status")"
check "5432 not published on the host" "no" "$(ss -tlnH | awk '{print $4}' | grep -qE '[:.]5432$' && echo yes || echo no)"

section "6) PostgreSQL"
# sql [DATABASE] QUERY - runs as the superuser over the container's local socket
sql() {
    local db='$POSTGRES_DB'; [[ $# -eq 2 ]] && { db="$1"; shift; }
    docker exec "$CID" sh -c "PGPASSWORD=\"\$(cat /run/secrets/bekom_db_password)\" psql -X -U \"\$POSTGRES_USER\" -d \"$db\" -tA -F' | ' -c \"\$1\"" sh "$1" 2>&1 | cut -c1-120
}
dbs=$(sql postgres "select string_agg(datname, ',' order by datname) from pg_database where not datistemplate")
check "app database bekom exists and accepts connections" "bekom" "$(sql 'select current_database()')"
echo "        databases: $dbs"
check "ssl" "on" "$(sql postgres 'show ssl')"
check "ssl_min_protocol_version" "TLSv1.3" "$(sql postgres 'show ssl_min_protocol_version')"
check "password_encryption" "scram-sha-256" "$(sql postgres 'show password_encryption')"
check "log_connections" "on" "$(sql postgres 'show log_connections')"
check "hba_file" "/etc/postgresql/pg_hba.conf" "$(sql postgres 'show hba_file')"
check "bekom_app is superuser" "f" "$(sql postgres "select rolsuper from pg_roles where rolname = 'bekom_app'")"
check "bekom_app owns the app database" "bekom_app" "$(sql "select pg_get_userbyid(datdba) from pg_database where datname = current_database()")"
check "PUBLIC may not connect" "f" "$(sql "select has_database_privilege('public', current_database(), 'CONNECT')")"
echo "        pg_hba rules (type | database | user | address | method):"
sql postgres "select type, array_to_string(database, ','), array_to_string(user_name, ','), coalesce(address || '/' || netmask, ''), auth_method from pg_hba_file_rules order by rule_number" | sed 's/^/          /'
conns=$(sql "select count(*), count(*) filter (where s.ssl and s.version = 'TLSv1.3') from pg_stat_activity a join pg_stat_ssl s using (pid) where a.usename = 'bekom_app'")
total=${conns%% |*}; tls=${conns##*| }
if [[ "$total" =~ ^[0-9]+$ && "$total" -gt 0 && "$total" == "$tls" ]]; then got="all"; else got="$tls of $total"; fi
check "app connections using TLS 1.3" "all" "$got"

section "7) Connection log (refused attempts and accepted app logins, last hour)"
docker logs --since 1h "$CID" 2>&1 | grep -E 'FATAL|connection authorized: user=bekom_app' | tail -6 | cut -c1-170 | sed 's/^/  /'
echo "  (refused attempts appear after running test-firewall.sh on vm-app)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
