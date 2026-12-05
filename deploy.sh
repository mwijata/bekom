#!/usr/bin/env bash
# Linux counterpart of deploy.ps1. Run on the swarm MANAGER (vm-app).
#
#   sudo ./deploy.sh                                  # single host: all tiers on this node
#   sudo ./deploy.sh --db-node vm-db                  # two hosts: client+firewall+app here, db on vm-db
#   sudo ./deploy.sh --db-node vm-db --port 9090
#   sudo ./deploy.sh --remove [--purge]               # remove stack (and secrets / db volume)
#
# Without a registry the custom images (backend, firewall, frontend) exist only on
# the node that built them, so every service that uses them is pinned to this node.
# vm-db only runs postgres:16-alpine, which it pulls from Docker Hub itself.
#
# Admin password: taken from $BEKOM_ADMIN_PASSWORD, otherwise asked for (hidden
# input) or, without a terminal, generated and shown once.
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

STACK=bekom
PORT=8080
DB_NODE=""
TAG="$(date +%Y%m%d-%H%M%S)"
SKIP_BUILD=0
REMOVE=0
PURGE=0
ADVERTISE_ADDR=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --db-node)        DB_NODE="${2:-}"; shift 2 ;;
        --port)           PORT="${2:-}"; shift 2 ;;
        --stack)          STACK="${2:-}"; shift 2 ;;
        --advertise-addr) ADVERTISE_ADDR="${2:-}"; shift 2 ;;
        --skip-build)     SKIP_BUILD=1; TAG=latest; shift ;;
        --remove)         REMOVE=1; shift ;;
        --purge)          PURGE=1; shift ;;
        -h|--help)        sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done
[[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT >= 1 && PORT <= 65535 )) || { echo "Invalid --port" >&2; exit 1; }

step() { printf '\033[36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33mWARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

docker info >/dev/null 2>&1 || die "Docker is not reachable. Run with sudo, or run setup-node.sh first."

random_secret() { head -c "${1:-24}" /dev/urandom | base64 | tr -d '+/=\n'; }

# ---------------------------------------------------------------- remove
if (( REMOVE )); then
    step "Removing stack '$STACK'"
    docker stack rm "$STACK" || true
    if (( PURGE )); then
        step "Waiting for containers to stop"
        for _ in $(seq 30); do
            [[ -z "$(docker ps -q --filter "label=com.docker.stack.namespace=$STACK")" ]] && break
            sleep 2
        done
        sleep 3
        docker volume rm "${STACK}_db_data" 2>/dev/null || true
        docker secret rm bekom_db_password bekom_admin_password 2>/dev/null || true
        echo "The database volume lives on the db node. To wipe it there too run on vm-db:"
        echo "  sudo docker volume rm ${STACK}_db_data"
    fi
    echo "Done."
    exit 0
fi

# ---------------------------------------------------------------- swarm
if [[ "$(docker info --format '{{.Swarm.LocalNodeState}}')" != "active" ]]; then
    step "Initializing Docker Swarm on this node"
    if [[ -n "$ADVERTISE_ADDR" ]]; then
        docker swarm init --advertise-addr "$ADVERTISE_ADDR"
    else
        docker swarm init || die "swarm init failed; re-run with --advertise-addr <this VM's IP>"
    fi
fi
[[ "$(docker info --format '{{.Swarm.ControlAvailable}}')" == "true" ]] \
    || die "This node is not a swarm manager. Run deploy.sh on vm-app."

SELF_ID="$(docker info --format '{{.Swarm.NodeID}}')"
SELF_NAME="$(docker node inspect --format '{{.Description.Hostname}}' "$SELF_ID")"

if [[ -z "$DB_NODE" ]]; then
    step "Single-host mode: labeling $SELF_NAME for client, app and db"
    docker node update --label-add bekom.client=true --label-add bekom.app=true \
        --label-add bekom.db=true "$SELF_ID" >/dev/null
else
    docker node inspect "$DB_NODE" >/dev/null 2>&1 \
        || die "Node '$DB_NODE' is not in the swarm. On vm-db run the 'docker swarm join' command first. Nodes: $(docker node ls --format '{{.Hostname}}' | tr '\n' ' ')"
    DB_ID="$(docker node inspect --format '{{.ID}}' "$DB_NODE")"
    [[ "$DB_ID" != "$SELF_ID" ]] || die "--db-node must be a different machine than this manager."
    [[ "$(docker node inspect --format '{{.Status.State}}' "$DB_ID")" == "ready" ]] \
        || die "Node '$DB_NODE' is not ready (docker node ls)."

    step "Two-host mode: client+firewall+app on $SELF_NAME, db on $DB_NODE"
    # Strict placement: remove labels that would let a tier land on the wrong VM.
    for node in $(docker node ls -q); do
        for label in bekom.client bekom.app bekom.db; do
            docker node update --label-rm "$label" "$node" >/dev/null 2>&1 || true
        done
    done
    docker node update --label-add bekom.client=true --label-add bekom.app=true "$SELF_ID" >/dev/null
    docker node update --label-add bekom.db=true "$DB_ID" >/dev/null
fi

# ---------------------------------------------------------------- images
BACKEND_IMAGE="bekom-backend:$TAG"
FIREWALL_IMAGE="bekom-firewall:$TAG"
FRONTEND_IMAGE="bekom-frontend:$TAG"
if (( ! SKIP_BUILD )); then
    for svc in backend firewall frontend; do
        step "Building bekom-$svc:$TAG"
        docker build -q -t "bekom-$svc:$TAG" -t "bekom-$svc:latest" "./$svc"
    done
fi

# ---------------------------------------------------------------- secrets
secret_exists() { docker secret inspect "$1" >/dev/null 2>&1; }

step "Ensuring swarm secrets"
if ! secret_exists bekom_db_password; then
    random_secret 24 | docker secret create bekom_db_password - >/dev/null
fi
ADMIN_CREATED=0
ADMIN_GENERATED=0
if ! secret_exists bekom_admin_password; then
    ADMIN_PW="${BEKOM_ADMIN_PASSWORD:-}"
    if [[ -z "$ADMIN_PW" && -t 0 ]]; then
        read -r -s -p "Choose the bekom admin password (empty = generate): " ADMIN_PW; echo
    fi
    if [[ -z "$ADMIN_PW" ]]; then ADMIN_PW="$(random_secret 12)"; ADMIN_GENERATED=1; fi
    printf '%s' "$ADMIN_PW" | docker secret create bekom_admin_password - >/dev/null
    ADMIN_CREATED=1
fi

# ---------------------------------------------------------------- deploy
step "Deploying stack '$STACK'"
BEKOM_BACKEND_IMAGE="$BACKEND_IMAGE" BEKOM_FIREWALL_IMAGE="$FIREWALL_IMAGE" \
BEKOM_FRONTEND_IMAGE="$FRONTEND_IMAGE" BEKOM_PORT="$PORT" \
    docker stack deploy --prune --resolve-image never -c docker-stack.yml "$STACK"

step "Waiting for services to converge (max 5 min)"
deadline=$(( $(date +%s) + 300 ))
while :; do
    lines="$(docker stack services "$STACK" --format '{{.Name}} {{.Replicas}}' 2>/dev/null || true)"
    total=$(grep -c . <<<"$lines" || true)
    not_ready=$(awk '{split($2, r, "/"); if (r[1] != r[2]) n++} END {print n+0}' <<<"$lines")
    (( total >= 4 && not_ready == 0 )) && break
    if (( $(date +%s) > deadline )); then
        warn "Services not ready after 5 minutes:"; echo "$lines"
        warn "Inspect: sudo docker service ps --no-trunc ${STACK}_app   (or ${STACK}_db)"
        break
    fi
    echo "   $(tr '\n' '|' <<<"$lines")"
    sleep 5
done

URL="http://localhost:$PORT"
healthy=0
for _ in $(seq 12); do
    if h="$(curl -fsS --max-time 5 "$URL/api/health" 2>/dev/null)"; then
        echo "   health: $h"
        grep -q '"db":"ok"' <<<"$h" && { healthy=1; break; }
    fi
    sleep 5
done

# ---------------------------------------------------------------- summary
echo
step "Where each container runs"
docker stack ps "$STACK" --filter desired-state=running --format '   {{.Name}} -> {{.Node}}  ({{.CurrentState}})'
echo
if (( healthy )); then
    MY_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')"
    printf '\033[32mbekom is running at http://%s:%s\033[0m\n' "${MY_IP:-localhost}" "$PORT"
else
    warn "Health check did not pass yet. Logs: sudo docker service logs ${STACK}_app"
fi
if (( ADMIN_CREATED )); then
    if (( ADMIN_GENERATED )); then
        printf '\033[33mAdmin login: admin / %s  (shown only once, save it in a password manager)\033[0m\n' "$ADMIN_PW"
    else
        echo "Admin login: admin / <the password you chose>"
    fi
else
    echo "Admin password unchanged (secret already existed; use --remove --purge to reset)."
fi
