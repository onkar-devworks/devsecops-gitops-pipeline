# GitOps config repo (seed)

This folder is pushed to its own repository (`platform/orders-gitops` in the local Gitea)
by `scripts/up.sh`. Argo CD watches that repository, and Jenkins is the only writer:
it commits a new **signed image digest** to `orders-api/overlays/<env>` after every
security gate has passed.

```
bootstrap/root-app.yaml        app of apps, applied once
apps/                          AppProjects + Applications (managed by root)
platform/admission-policies/   namespaces + ValidatingAdmissionPolicies (cluster guardrails)
orders-api/base/               hardened Deployment, Service, NetworkPolicies, PDB
orders-api/overlays/{dev,prod} per-environment image digest, replicas and NodePort
```

`GITOPS_REPO_URL` is a placeholder that `scripts/up.sh` replaces with the real repository URL.
