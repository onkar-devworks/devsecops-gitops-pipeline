#!/usr/bin/env bash
# Pushes a deliberately insecure change on a feature branch, to watch the gates stop it.
# Nothing here is ever pushed to GitHub: the fake credential is generated at run time.
source "$(dirname "$0")/lib.sh"
need git curl

BRANCH="demo/insecure-change"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
AUTH="$GITEA_ADMIN:$(cat "$SECRETS/gitea_admin_password")"
git clone --quiet "http://$AUTH@localhost:3000/$ORG/orders-api.git" "$work/repo"
cd "$work/repo"
git checkout --quiet -B "$BRANCH"

# A fake, randomly generated AWS-style key pair (not a real credential).
key_id="AKIA$(rand_from 'A-Z2-7' 16)"
key_secret="$(rand_from 'A-Za-z0-9/+' 40)"

cat > app/src/orders_api/legacy_import.py <<PY
"""Legacy bulk import, 'temporarily' copied in from an old script."""

import hashlib
import subprocess

import yaml

AWS_ACCESS_KEY_ID = "${key_id}"
AWS_SECRET_ACCESS_KEY = "${key_secret}"


def import_orders(path: str) -> list:
    with open(path) as fh:
        data = yaml.load(fh)  # untrusted file, full loader
    subprocess.call(f"aws s3 cp {path} s3://orders-archive/", shell=True)
    return data


def checksum(payload: bytes) -> str:
    return hashlib.md5(payload).hexdigest()
PY

# Old pins with known, fixable CVEs.
printf 'Jinja2==2.11.2\nurllib3==1.24.1\n' >> app/requirements.txt

git add -A
git -c user.name="Dev Eloper" -c user.email=dev@devsecops.local commit --quiet -m "feat: add legacy bulk import"
git push --quiet --force origin "$BRANCH"
log "pushed $BRANCH; Jenkins picks it up on the next branch scan (or click 'Scan Multibranch Pipeline Now')"
