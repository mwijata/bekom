#!/usr/bin/env bash
# Remote-access test for the app server. Run on ANOTHER host (vm-db), not on vm-app:
# traffic from vm-app to itself goes over loopback and never hits the firewall.
#
#   ./test-telnet.sh 10.0.2.10
#
# Expected: 23/tcp (telnet) is "filtered" (ufw drops it, the client times out),
# while 8443/tcp (the HTTPS service) is "open". Each telnet attempt is logged on vm-app:
#   sudo journalctl -k --since "10 min ago" | grep 'DPT=23 '
set -uo pipefail

TARGET="${1:-10.0.2.10}"
[[ "$TARGET" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { echo "Usage: $0 <IP of vm-app>" >&2; exit 1; }

PASS=0; FAIL=0
check() {   # check NAME expected got
    if [[ "$2" == "$3" ]]; then printf '  \033[32mPASS\033[0m  %-40s expected %-9s got %s\n' "$1" "$2" "$3"; ((PASS++))
    else printf '  \033[31mFAIL\033[0m  %-40s expected %-9s got %s\n' "$1" "$2" "$3"; ((FAIL++)); fi
}
probe() {   # probe PORT -> open | closed (RST, nothing listening) | filtered (dropped, timeout)
    timeout 3 bash -c "</dev/tcp/$TARGET/$1" 2>/dev/null
    case $? in 0) echo open ;; 124) echo filtered ;; *) echo closed ;; esac
}

printf '\033[36mRemote access to the app server %s (from %s)\033[0m\n' "$TARGET" "$(hostname)"
for _ in 1 2 3; do r=$(probe 23); done        # several attempts so they show up in the log
check "telnet 23/tcp is blocked by the firewall" filtered "$r"
check "HTTPS 8443/tcp still reachable" open "$(probe 8443)"

if command -v telnet >/dev/null 2>&1; then
    printf '\n\033[36mWhat a telnet client sees (stopped after 5 s):\033[0m\n'
    timeout 5 telnet "$TARGET" 23 2>&1 | sed 's/^/  /'
    echo "  ...no answer: packets are dropped"
fi

printf '\nOn vm-app the attempts are logged:\n  sudo journalctl -k --since "10 min ago" | grep "DPT=23 "\n'
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
