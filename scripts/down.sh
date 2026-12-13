#!/usr/bin/env bash
# Removes everything up.sh created, including volumes and generated secrets.
source "$(dirname "$0")/lib.sh"
compose down -v --remove-orphans || true
docker rm -f kind-registry >/dev/null 2>&1 || true
kind delete cluster --name "$CLUSTER" || true
rm -rf "$SECRETS"
log "lab removed"
