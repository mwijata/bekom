#!/usr/bin/env bash
# Linux counterpart of test-firewall.ps1. Run on vm-app (needs sudo for the
# docker checks), or from any Linux machine with --no-docker.
#
#   sudo ./test-firewall.sh
#   sudo ./test-firewall.sh --db-ip 10.0.2.11
#   ./test-firewall.sh --url https://10.0.2.10:8443 --http-url http://10.0.2.10:8080 --no-docker
#
# The server certificate is verified against ./tls/bekom.crt (written by deploy.sh);
# without that file the TLS checks still run but certificate verification is skipped.
set -uo pipefail
cd "$(dirname "$(readlink -f "$0")")" || exit 1

URL="https://localhost:8443"
HTTP_URL="http://localhost:8080"
STACK=bekom
DB_IP=""
USE_DOCKER=1
while [[ $# -gt 0 ]]; do
    case "$1" in
        --url)       URL="${2%/}"; shift 2 ;;
        --http-url)  HTTP_URL="${2%/}"; shift 2 ;;
        --stack)     STACK="$2"; shift 2 ;;
        --db-ip)     DB_IP="$2"; shift 2 ;;
        --no-docker) USE_DOCKER=0; shift ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done

command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 1; }
command -v openssl >/dev/null || { echo "openssl is required" >&2; exit 1; }

CERT=./tls/bekom.crt
if [[ -f "$CERT" ]]; then CURL_TLS=(--cacert "$CERT"); else CURL_TLS=(-k); fi
HOSTPORT=$(python3 -c 'import sys, urllib.parse as u; p = u.urlsplit(sys.argv[1]); print(f"{p.hostname}:{p.port or 443}")' "$URL")
SNI=${HOSTPORT%:*}

PASS=0; FAIL=0
section() { printf '\n\033[36m%s\033[0m\n' "$*"; }
check() {   # check NAME "expected values" got
    if [[ " $2 " == *" $3 "* ]]; then printf '  \033[32mPASS\033[0m  %-47s expected %-8s got %s\n' "$1" "$2" "$3"; ((PASS++))
    else printf '  \033[31mFAIL\033[0m  %-47s expected %-8s got %s\n' "$1" "$2" "$3"; ((FAIL++)); fi
}
urlenc() { python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }
login() {   # login USER PASS -> HTTP status
    python3 -c 'import json, sys; print(json.dumps({"username": sys.argv[1], "password": sys.argv[2]}))' "$1" "$2" |
        curl -s "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' --max-time 10 \
             -H 'Content-Type: application/json' --data-binary @- "$URL/api/auth/login"
}
get() { curl -s "${CURL_TLS[@]}" -o /dev/null -w '%{http_code}' --max-time 10 "$URL$1"; }
handshake() {   # handshake -tls1_3|-tls1_2 -> "ok <protocol> <cipher>" or "refused"
    local out
    # Success prints e.g. "New, TLSv1.3, Cipher is TLS_AES_256_GCM_SHA384"; failure "New, (NONE), Cipher is (NONE)"
    out=$(openssl s_client -connect "$HOSTPORT" -servername "$SNI" "$1" </dev/null 2>/dev/null |
          sed -n 's/^New, \(TLSv[0-9.]*\), Cipher is \([A-Z0-9_-]*\)$/\1 \2/p' | head -1)
    if [[ -n "$out" ]]; then echo "ok $out"; else echo refused; fi
}

section "0) Service is up (over HTTPS)"
check "GET /api/health" "200" "$(get /api/health)"
curl -s "${CURL_TLS[@]}" --max-time 5 "$URL/api/health"; echo

section "0a) TLS 1.3 on the application server ($HOSTPORT)"
r13=$(handshake -tls1_3)
check "TLS 1.3 handshake" "ok" "${r13%% *}"
[[ "$r13" == ok* ]] && echo "        negotiated: ${r13#ok }"
check "TLS 1.2 handshake is refused" "refused" "$(handshake -tls1_2 | cut -d' ' -f1)"
if [[ -f "$CERT" ]]; then
    v=$(curl -s --cacert "$CERT" -o /dev/null -w '%{ssl_verify_result}' --max-time 5 "$URL/api/health")
    check "Certificate verifies against tls/bekom.crt" "0" "$v"
    openssl x509 -in "$CERT" -noout -subject -enddate -ext subjectAltName 2>/dev/null | sed 's/^/        /'
fi
redir=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 5 "$HTTP_URL/api/health")
check "Plain HTTP answers only with a redirect" "301" "${redir%% *}"
check "Redirect target uses https://" "yes" "$([[ "${redir#* }" == https://* ]] && echo yes || echo no)"
echo "        $HTTP_URL/api/health -> ${redir#* }"
hsts=$(curl -s "${CURL_TLS[@]}" -D - -o /dev/null --max-time 5 "$URL/api/health" | grep -ci '^strict-transport-security:')
check "HSTS header present" "1" "$hsts"

if (( USE_DOCKER )); then
    section "0b) Two-host placement (app tier and data tier on different VMs)"
    docker stack ps "$STACK" --filter desired-state=running --format '  {{.Name}} -> {{.Node}}'
    db_node=$(docker service ps "${STACK}_db" --filter desired-state=running --format '{{.Node}}' | sort -u)
    app_nodes=$(docker service ps "${STACK}_app" --filter desired-state=running --format '{{.Node}}' | sort -u)
    if [[ -n "$db_node" && -n "$app_nodes" ]] && ! grep -qx "$db_node" <<<"$app_nodes"; then
        check "db runs on a different host than app" "yes" "yes"
    else
        check "db runs on a different host than app" "yes" "no"
    fi
fi

if [[ -n "$DB_IP" ]]; then
    section "0c) Database is not reachable from outside the overlay network"
    if timeout 3 bash -c "</dev/tcp/$DB_IP/5432" 2>/dev/null; then got=open; else got=closed; fi
    check "TCP $DB_IP:5432 from this machine" "closed" "$got"
fi

if [[ $EUID -eq 0 ]] && command -v ufw >/dev/null 2>&1 && ufw status | grep -q "^Status: active"; then
    section "0d) Remote access: telnet (23/tcp) blocked on the app server"
    rule=$(ufw status | grep -E '^23/tcp +DENY' | head -1)
    check "ufw rule 23/tcp DENY (logged)" "yes" "$([[ -n "$rule" ]] && echo yes || echo no)"
    [[ -n "$rule" ]] && echo "        $(tr -s ' ' <<<"$rule")"
    hits=$(journalctl -k --since "1 hour ago" --no-pager 2>/dev/null | grep 'UFW BLOCK' | grep ' DPT=23 ')
    echo "        telnet attempts logged in the last hour: $(grep -c . <<<"$hits")"
    tail -3 <<<"$hits" | sed -nE 's/^(.{15}).*(SRC=[^ ]+) (DST=[^ ]+).*(DPT=23).*/        \1  \2 \3 \4/p'
    echo "        (generate attempts from vm-db with: ./test-telnet.sh <IP of vm-app>)"
fi

APP_CID=""
(( USE_DOCKER )) && APP_CID=$(docker ps -q --filter "name=${STACK}_app" --filter status=running | head -1)
if [[ -n "$APP_CID" ]]; then
    section "0e) Database access from the application container (hardened db server)"
    # Runs inside an app container: the only place on the backend network allowed to reach the db.
    probe=$(docker exec -i "$APP_CID" python - 2>&1 <<'PY'
import psycopg
pw = open("/run/secrets/bekom_db_app_password").read().strip()
ca = "/run/secrets/bekom_db_tls_cert"
q = ("select s.version, r.rolsuper from pg_stat_ssl s join pg_roles r on r.rolname = current_user "
     "where s.pid = pg_backend_pid()")
def probe(label, **kw):
    try:
        with psycopg.connect(host="db", dbname="bekom", connect_timeout=5, **kw) as c:
            ver, sup = c.execute(q).fetchone()
            print(f"{label}|ok|{ver}|{sup}")
    except Exception as e:
        print(f"{label}|refused|{str(e).split('FATAL:')[-1].strip().splitlines()[-1][:110]}")
probe("tls", user="bekom_app", password=pw, sslmode="verify-full", sslrootcert=ca)
probe("plain", user="bekom_app", password=pw, sslmode="disable")
probe("tls12", user="bekom_app", password=pw, sslmode="verify-full", sslrootcert=ca, ssl_max_protocol_version="TLSv1.2")
probe("superuser", user="bekom", password="guess", sslmode="verify-full", sslrootcert=ca)
PY
)
    field() { awk -F'|' -v l="$1" -v f="$2" '$1 == l {print $f}' <<<"$probe"; }
    check "app -> db over TLS (cert + host name verified)" "ok" "$(field tls 2)"
    check "negotiated protocol" "TLSv1.3" "$(field tls 3)"
    check "app role bekom_app is not a superuser" "False" "$(field tls 4)"
    check "unencrypted connection is refused" "refused" "$(field plain 2)"
    echo "        $(field plain 3)"
    check "TLS 1.2 connection is refused" "refused" "$(field tls12 2)"
    check "superuser login over the network is refused" "refused" "$(field superuser 2)"
    echo "        $(field superuser 3)"
    grep -q '|' <<<"$probe" || echo "        probe output: $probe"
fi

section "1) SQL injection in POST: passes through (401 from app) and is LOGGED"
check "SQLi \"' ORDER BY 1--\" (example from the task)" "401" "$(login "admin' ORDER BY 1--" x)"
check "SQLi UNION SELECT" "401" "$(login "x' UNION SELECT 1,2--" x)"

section "2) XSS in GET: BLOCKED with 403"
check "XSS \"<Script>prompt()</Script>\" (task example)" "403" "$(get "/api/users?q=$(urlenc '<Script>prompt()</Script>')")"
check "XSS <script>alert(1)</script>" "403" "$(get "/api/users?q=$(urlenc '<script>alert(1)</script>')")"
check "XSS double-encoded <img onerror>" "403" "$(get "/api/users?q=$(urlenc "$(urlenc '<img src=x onerror=alert(document.cookie)>')")")"
check "XSS javascript: URI" "403" "$(get "/api/users?q=$(urlenc 'javascript:alert(1)')")"
check "Benign GET reaches the app (401)" "401" "$(get '/api/users?q=alice')"

section "3) Brute force on login: passes through (401/429) and is LOGGED"
for i in 1 2 3 4 5 6 7; do code=$(login bf-victim "wrong-$i"); done
check "7 failed logins on one account" "401 429" "$code"
for i in 1 2 3 4 5 6; do code=$(login "spray-user-$i" 'Winter2026!'); done
check "Password spraying (6 accounts)" "401" "$code"

if (( USE_DOCKER )); then
    section "Firewall events (last 2 minutes)"
    docker service logs --raw --since 2m "${STACK}_firewall" 2>&1 | grep '^{' | tail -40
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
