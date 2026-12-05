#!/usr/bin/env bash
# Linux counterpart of test-firewall.ps1. Run on vm-app (needs sudo for the
# docker checks), or from any Linux machine with --no-docker.
#
#   sudo ./test-firewall.sh
#   sudo ./test-firewall.sh --url http://192.168.1.20:8080 --db-ip 192.168.1.21
#   ./test-firewall.sh --url http://192.168.1.20:8080 --no-docker
set -uo pipefail

URL="http://localhost:8080"
STACK=bekom
DB_IP=""
USE_DOCKER=1
while [[ $# -gt 0 ]]; do
    case "$1" in
        --url)       URL="${2%/}"; shift 2 ;;
        --stack)     STACK="$2"; shift 2 ;;
        --db-ip)     DB_IP="$2"; shift 2 ;;
        --no-docker) USE_DOCKER=0; shift ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done

PASS=0; FAIL=0
section() { printf '\n\033[36m%s\033[0m\n' "$*"; }
check() {   # check NAME "expected codes" got
    if [[ " $2 " == *" $3 "* ]]; then printf '  \033[32mPASS\033[0m  %-45s expected %-8s got %s\n' "$1" "$2" "$3"; ((PASS++))
    else printf '  \033[31mFAIL\033[0m  %-45s expected %-8s got %s\n' "$1" "$2" "$3"; ((FAIL++)); fi
}
urlenc() { python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }
login() {   # login USER PASS -> HTTP status
    python3 -c 'import json, sys; print(json.dumps({"username": sys.argv[1], "password": sys.argv[2]}))' "$1" "$2" |
        curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H 'Content-Type: application/json' \
             --data-binary @- "$URL/api/auth/login"
}
get() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$URL$1"; }

command -v python3 >/dev/null || { echo "python3 is required" >&2; exit 1; }

section "0) Service is up"
check "GET /api/health" "200" "$(get /api/health)"
curl -s --max-time 5 "$URL/api/health"; echo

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
    section "Firewall events (last 25)"
    docker service logs --raw --tail 25 "${STACK}_firewall" 2>&1
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
