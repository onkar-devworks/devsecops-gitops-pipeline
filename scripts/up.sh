#!/usr/bin/env bash
# Brings up the whole lab: kind + local registry + Gitea + Argo CD + Jenkins.
# Safe to re-run; every step checks what already exists.
source "$(dirname "$0")/lib.sh"
need docker kind kubectl git curl jq

mkdir -p "$SECRETS"; chmod 700 "$SECRETS"
export DOCKER_GID="$(stat -c '%g' /var/run/docker.sock 2>/dev/null || echo 0)"

# --- 1. Cluster + registry ------------------------------------------------------------
if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  log "creating kind cluster '$CLUSTER'"
  kind create cluster --config "$PLATFORM/kind/cluster.yaml" --wait 120s
fi
kubectl config use-context "kind-$CLUSTER" >/dev/null

if [ "$(docker inspect -f '{{.State.Running}}' kind-registry 2>/dev/null)" != "true" ]; then
  log "starting local registry on localhost:5001"
  docker run -d --restart=always --name kind-registry -p 127.0.0.1:5001:5000 --network kind registry:3 >/dev/null
fi
for node in $(kind get nodes --name "$CLUSTER"); do
  docker exec "$node" mkdir -p /etc/containerd/certs.d/localhost:5001
  echo '[host."http://kind-registry:5000"]' | docker exec -i "$node" cp /dev/stdin /etc/containerd/certs.d/localhost:5001/hosts.toml
done

# --- 2. Secrets (generated once, never committed) -------------------------------------
log "generating local secrets in platform/.secrets"
secret_file jenkins_admin_password rand 24
secret_file gitea_admin_password   rand 24
secret_file cosign_password        rand 32
if [ ! -s "$SECRETS/cosign.key" ]; then
  docker run --rm -u "$(id -u):$(id -g)" -v "$SECRETS:/out" -w /out \
    -e COSIGN_PASSWORD="$(cat "$SECRETS/cosign_password")" \
    gcr.io/projectsigstore/cosign:v3.1.6 generate-key-pair --output-key-prefix cosign >/dev/null
fi
# Placeholders so compose can start before the real tokens exist.
for f in gitea_token argocd_token; do [ -e "$SECRETS/$f" ] || : > "$SECRETS/$f"; done
# The directory is 0700 (only you can open it). The files themselves must be readable by
# the non-root users inside the containers they are mounted into as compose secrets.
fix_secret_perms() { chmod 0644 "$SECRETS"/*; }
fix_secret_perms

# --- 3. Gitea: users, org, repos, webhook ---------------------------------------------
log "starting Gitea"
compose up -d gitea
wait_for "Gitea" curl -fsS "$GITEA_URL/api/healthz"
docker exec -u git gitea gitea admin user list | grep -q "$GITEA_ADMIN" || \
  docker exec -u git gitea gitea admin user create --admin --username "$GITEA_ADMIN" \
    --password "$(cat "$SECRETS/gitea_admin_password")" --email admin@devsecops.local --must-change-password=false >/dev/null

gitea_api GET "/orgs/$ORG" >/dev/null 2>&1 || \
  gitea_api POST /orgs "{\"username\":\"$ORG\",\"visibility\":\"private\"}" >/dev/null
for repo in orders-api orders-gitops; do
  gitea_api GET "/repos/$ORG/$repo" >/dev/null 2>&1 || \
    gitea_api POST "/orgs/$ORG/repos" "{\"name\":\"$repo\",\"private\":true,\"default_branch\":\"main\"}" >/dev/null
done

# Machine users: jenkins-bot (write), argocd-reader (read only).
for u in jenkins-bot argocd-reader; do
  gitea_api GET "/users/$u" >/dev/null 2>&1 || \
    gitea_api POST /admin/users "{\"username\":\"$u\",\"email\":\"$u@devsecops.local\",\"password\":\"$(rand 32)\",\"must_change_password\":false}" >/dev/null
done
gitea_api PUT "/repos/$ORG/orders-api/collaborators/jenkins-bot"    '{"permission":"read"}'  >/dev/null
gitea_api PUT "/repos/$ORG/orders-gitops/collaborators/jenkins-bot" '{"permission":"write"}' >/dev/null
gitea_api PUT "/repos/$ORG/orders-gitops/collaborators/argocd-reader" '{"permission":"read"}' >/dev/null

new_token() { # user scopes-json -> token (created through the admin "sudo" header)
  curl -fsS -X POST -u "$GITEA_ADMIN:$(cat "$SECRETS/gitea_admin_password")" -H 'Content-Type: application/json' \
    -H "Sudo: $1" "$GITEA_URL/api/v1/users/$1/tokens" \
    -d "{\"name\":\"$1-$(date +%s)\",\"scopes\":$2}" | jq -r .sha1
}
[ -s "$SECRETS/gitea_token" ]        || new_token jenkins-bot   '["write:repository","read:user"]' > "$SECRETS/gitea_token"
[ -s "$SECRETS/gitea_reader_token" ] || new_token argocd-reader '["read:repository"]'            > "$SECRETS/gitea_reader_token"

ADMIN_AUTH="$GITEA_ADMIN:$(cat "$SECRETS/gitea_admin_password")"
if ! git ls-remote "http://$ADMIN_AUTH@localhost:3000/$ORG/orders-api.git" 2>/dev/null | grep -q refs/heads/main; then
  log "pushing this repository to Gitea as $ORG/orders-api"
  git -C "$ROOT" push --quiet "http://$ADMIN_AUTH@localhost:3000/$ORG/orders-api.git" HEAD:refs/heads/main
fi
GITOPS_URL="http://gitea:3000/$ORG/orders-gitops.git"
if ! git ls-remote "http://$ADMIN_AUTH@localhost:3000/$ORG/orders-gitops.git" 2>/dev/null | grep -q refs/heads/main; then
  log "seeding $ORG/orders-gitops from gitops/"
  tmp="$(mktemp -d)"; cp -r "$ROOT/gitops/." "$tmp/"
  grep -rl GITOPS_REPO_URL "$tmp" | xargs sed -i "s#GITOPS_REPO_URL#$GITOPS_URL#g"
  cp "$SECRETS/cosign.pub" "$tmp/platform/cosign.pub"
  git -C "$tmp" init --quiet -b main
  git -C "$tmp" add -A
  git -C "$tmp" -c user.name="Platform Bootstrap" -c user.email=platform@devsecops.local commit --quiet -m "bootstrap: GitOps config for orders-api"
  git -C "$tmp" push --quiet "http://$ADMIN_AUTH@localhost:3000/$ORG/orders-gitops.git" main
  rm -rf "$tmp"
fi

# Push events on the GitOps repo go straight to Argo CD, so syncs don't wait for polling.
if ! gitea_api GET "/repos/$ORG/orders-gitops/hooks" | jq -e '.[] | select(.config.url | test("api/webhook"))' >/dev/null; then
  gitea_api POST "/repos/$ORG/orders-gitops/hooks" \
    '{"type":"gitea","active":true,"events":["push"],"config":{"url":"https://devsecops-control-plane:30443/api/webhook","content_type":"json"}}' >/dev/null
fi

# --- 4. Argo CD -----------------------------------------------------------------------
log "installing Argo CD v3.6.6"
kubectl get ns argocd >/dev/null 2>&1 || kubectl create namespace argocd >/dev/null
tmp="$(mktemp -d)"; cp "$PLATFORM"/argocd/* "$tmp/"
if [ -n "${ARGOCD_IMAGE:-}" ]; then
  # Mirror/air-gapped installs: use a copy of the same release from another registry.
  (cd "$tmp" && kubectl kustomize . | sed "s#quay.io/argoproj/argocd:v3.6.6#$ARGOCD_IMAGE#g") > "$tmp/rendered.yaml"
else
  kubectl kustomize "$tmp" > "$tmp/rendered.yaml"
fi
kubectl apply --server-side --force-conflicts -n argocd -f "$tmp/rendered.yaml" >/dev/null
rm -rf "$tmp"
kubectl -n argocd rollout status deploy/argocd-server deploy/argocd-repo-server --timeout=300s >/dev/null
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=300s >/dev/null

# Read-only credentials for the GitOps repo.
kubectl -n argocd apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: repo-orders-gitops
  labels: { argocd.argoproj.io/secret-type: repository }
stringData:
  type: git
  url: $GITOPS_URL
  username: argocd-reader
  password: $(cat "$SECRETS/gitea_reader_token")
YAML

ARGO_PW="$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)"
echo -n "$ARGO_PW" > "$SECRETS/argocd_admin_password"
docker image inspect devsecops/jenkins-agent:local >/dev/null 2>&1 || compose build jenkins-agent
if [ ! -s "$SECRETS/argocd_token" ]; then
  log "creating an API token for the Argo CD 'jenkins' account"
  docker run --rm --network kind --entrypoint sh devsecops/jenkins-agent:local -c \
    "argocd login devsecops-control-plane:30443 --username admin --password '$ARGO_PW' --insecure --grpc-web >/dev/null && \
     argocd account generate-token --account jenkins --id jenkins-ci" > "$SECRETS/argocd_token" 2>/dev/null \
    || warn "agent image not built yet; the token is created on the next run"
fi

fix_secret_perms
sed "s#GITOPS_REPO_URL#$GITOPS_URL#g" "$ROOT/gitops/bootstrap/root-app.yaml" | kubectl apply -f - >/dev/null

# --- 5. Jenkins ------------------------------------------------------------------------
log "building and starting Jenkins"
for img in devsecops/jenkins-controller:local devsecops/jenkins-agent:local; do
  docker image inspect "$img" >/dev/null 2>&1 || { compose build jenkins jenkins-agent; break; }
done
compose up -d jenkins jenkins-agent
if [ ! -s "$SECRETS/argocd_token" ]; then
  docker run --rm --network kind --entrypoint sh devsecops/jenkins-agent:local -c \
    "argocd login devsecops-control-plane:30443 --username admin --password '$ARGO_PW' --insecure --grpc-web >/dev/null && \
     argocd account generate-token --account jenkins --id jenkins-ci" > "$SECRETS/argocd_token"
  compose up -d --force-recreate jenkins
fi
wait_for "Jenkins agent to connect" sh -c \
  "curl -fsS -u admin:$(cat "$SECRETS/jenkins_admin_password") http://localhost:8080/computer/devsecops-agent/api/json | jq -e '.offline == false'"

cat <<INFO

  Jenkins   http://localhost:8080     admin / $(cat "$SECRETS/jenkins_admin_password")
  Argo CD   https://localhost:8443    admin / $ARGO_PW
  Gitea     http://localhost:3000     $GITEA_ADMIN / $(cat "$SECRETS/gitea_admin_password")
  App       http://localhost:8081 (dev)   http://localhost:8082 (prod)   after the first pipeline run

INFO
