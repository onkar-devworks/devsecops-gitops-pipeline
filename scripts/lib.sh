# Shared helpers for the scripts in this folder.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLATFORM="$ROOT/platform"
SECRETS="$PLATFORM/.secrets"
CLUSTER="devsecops"
GITEA_URL="http://localhost:3000"
GITEA_ADMIN="gitea-admin"
ORG="platform"

log()  { printf '\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m!!  %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mxx  %s\033[0m\n' "$*" >&2; exit 1; }

need() { for c in "$@"; do command -v "$c" >/dev/null || die "missing required tool: $c"; done; }

compose() { docker compose --project-directory "$PLATFORM" -f "$PLATFORM/docker-compose.yml" \
  $( [ -f "$PLATFORM/docker-compose.override.yml" ] && echo "-f $PLATFORM/docker-compose.override.yml" ) "$@"; }

# Random secret, alphanumeric so it is safe everywhere.
rand_from() { local s; s="$(head -c 1024 /dev/urandom | LC_ALL=C tr -dc "$1")"; printf '%s' "${s:0:$2}"; }
rand() { rand_from 'A-Za-z0-9' "${1:-32}"; }

secret_file() { # name [generator...]
  local f="$SECRETS/$1"; shift
  [ -s "$f" ] || "$@" > "$f"
}

gitea_api() { # method path [json]
  local m="$1" p="$2"; shift 2
  curl -fsS -X "$m" -u "$GITEA_ADMIN:$(cat "$SECRETS/gitea_admin_password")" \
    -H 'Content-Type: application/json' "$GITEA_URL/api/v1$p" ${1:+-d "$1"}
}

wait_for() { # description command...
  local what="$1"; shift
  for _ in $(seq 1 120); do "$@" >/dev/null 2>&1 && return 0; sleep 3; done
  die "timed out waiting for $what"
}

# Run the argocd CLI from the agent image on the kind network (no local install needed).
argocd_cli() {
  docker run --rm --network kind -v "$SECRETS:/secrets:ro" --entrypoint argocd \
    devsecops/jenkins-agent:local "$@"
}
