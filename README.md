# DevSecOps GitOps Pipeline: Jenkins + Argo CD on Kubernetes

A complete, security-first delivery pipeline you can run on a laptop. **Jenkins** builds and tests a service and runs it through a series of **security gates**. Only an image that passes every gate is **signed with cosign**, gets an **SBOM attestation**, and is promoted by a **Git commit**. **Argo CD** deploys that commit to Kubernetes, and the cluster itself rejects anything that is not a pinned, hardened image from the trusted registry.

> **New to the project or preparing for an interview?** Read [docs/PROJECT_EXPLAINED.md](docs/PROJECT_EXPLAINED.md). It walks through every tool, every stage and every design decision, with likely interview questions.

| Area | What this repo shows |
|---|---|
| CI | Jenkins 2.516 configured 100% as code (JCasC + Job DSL), multibranch pipeline, no executors on the controller, a dedicated WebSocket agent with every tool pinned |
| Secrets scanning | **Gitleaks** over the full Git history reachable from the build |
| SAST | **Semgrep** with project-specific rules (offline, versioned in Git) and **Bandit** |
| SCA | **Trivy** on the Python dependencies; gate on fixable HIGH/CRITICAL |
| IaC / policy as code | **Trivy config** + **Conftest (OPA/Rego)** on the Dockerfile; Conftest + **kubeconform** on the exact manifests Argo CD will apply |
| Image security | Distroless, non-root image; **Trivy image** scan (gate on fixable HIGH/CRITICAL, secrets in layers) |
| Supply chain | **Syft** SBOM (CycloneDX + SPDX), **cosign** signature + SBOM attestation stored as OCI referrers, verified before promotion |
| CD / GitOps | **Argo CD v3.6** app-of-apps, least-privilege AppProjects, auto-sync with prune + self-heal, Gitea webhook for instant syncs, CI token that can only `get`/`sync` |
| DAST | **OWASP ZAP** baseline scan against the freshly deployed dev environment |
| Runtime guardrails | **ValidatingAdmissionPolicy** (CEL): trusted registry + digest-pinned images only, non-root, read-only rootfs, no privilege escalation, limits. Pod Security Admission `restricted`. Default-deny NetworkPolicies |
| Release control | Manual approval gate in Jenkins before prod; prod gets the *same* signed digest that passed dev |

> **What was actually run.** Every screenshot below comes from a real run on 13 Dec 2026: a local 3-node **kind** cluster (Kubernetes v1.37), Argo CD v3.6.6, Jenkins 2.516.1, Gitea 1.27 and a local OCI registry, all in Docker. Build `main #8` passed every gate and was promoted to prod in 2 min 17 s. Branch `demo/insecure-change #3` was blocked by four gates at once. No mock-ups.

---

## Architecture

```mermaid
flowchart LR
  dev((Developer)) -->|git push| src[("Gitea<br/>platform/orders-api")]
  src -->|branch scan| jenkins

  subgraph jenkins["Jenkins (JCasC) + devsecops agent"]
    direction TB
    t[Unit tests + coverage gate] --> sg
    subgraph sg[Source gates, in parallel]
      gl[Gitleaks] ~~~ sem[Semgrep] ~~~ ban[Bandit] ~~~ sca[Trivy deps] ~~~ iac[Trivy config + Conftest]
    end
    sg --> build[docker buildx]
    build --> ig
    subgraph ig[Image gates]
      ti[Trivy image] ~~~ sbom[Syft SBOM]
    end
    ig --> sign[push, cosign sign + attest, verify]
    sign --> promote[kustomize set image digest<br/>kubeconform + Conftest<br/>git commit]
    promote --> wait[argocd app wait]
    wait --> zap[OWASP ZAP baseline]
    zap --> approve{{Manual approval}}
  end

  sign -->|image + signature + SBOM| reg[("Registry<br/>localhost:5001")]
  promote -->|deploy commit| gitops[("Gitea<br/>platform/orders-gitops")]
  gitops -->|webhook + poll| argo[Argo CD]
  subgraph k8s["kind cluster (k8s 1.37)"]
    argo -->|sync| devns[orders-dev]
    argo -->|sync| prodns[orders-prod]
    vap[[ValidatingAdmissionPolicy<br/>+ Pod Security restricted]] -.guards.- devns
    vap -.guards.- prodns
  end
  reg -->|pull by digest| devns
  reg -->|pull by digest| prodns
  approve -->|same digest| gitops
```

**The rule the whole design follows:** Jenkins never touches the cluster. It can only push an image and make a Git commit. Argo CD is the only thing that deploys, and the API server is the last line of defence.

---

## Screenshots (real run)

**1. A green run: every gate, the GitOps deploy, DAST and the prod promotion** (`main #8`)
![Jenkins pipeline graph](docs/screenshots/01-jenkins-pipeline-graph.png)

**2. Manual approval before prod.** The prompt shows the exact digest that will be promoted.
![Approval gate](docs/screenshots/03-jenkins-approval-gate.png)

**3. Gates doing their job.** A branch that adds a hard-coded AWS key, `shell=True`, `yaml.load`, MD5 and two vulnerable dependencies. Gitleaks, Semgrep, Bandit and Trivy all fail, and nothing is built, signed or deployed.
![Gates blocking an insecure change](docs/screenshots/05-jenkins-gates-blocking.png)

| Findings per scanner on the failed build | Semgrep findings (custom rules) |
|---|---|
| ![Security findings](docs/screenshots/06-jenkins-security-findings.png) | ![Semgrep](docs/screenshots/07-semgrep-findings.png) |

| Branches: `main` green, insecure branch red | Job page: test, coverage and per-scanner trends |
|---|---|
| ![Branches](docs/screenshots/04-jenkins-branches.png) | ![Trends](docs/screenshots/02-jenkins-job-trends.png) |

| Build artifacts: SBOMs, SARIF, cosign verification, rendered manifests | Trivy image report (published HTML) |
|---|---|
| ![Build summary](docs/screenshots/08-jenkins-build-summary.png) | ![Trivy report](docs/screenshots/09-trivy-image-report.png) |

**4. Argo CD:** app of apps, both environments and the platform guardrails Synced and Healthy
![Argo CD applications](docs/screenshots/10-argocd-applications.png)

| `orders-prod` resource tree (3 replicas over 2 workers) | App of apps |
|---|---|
| ![Prod tree](docs/screenshots/11-argocd-orders-prod-tree.png) | ![Root app](docs/screenshots/12-argocd-app-of-apps.png) |

| Deploy history: every entry is a Jenkins commit with the digest | The admission policy rejecting an unpinned tag (before the first build) |
|---|---|
| ![History](docs/screenshots/13-argocd-orders-dev-history.png) | ![Policy denied](docs/screenshots/15-argocd-admission-policy-denied.png) |

**5. The running service in prod** reports the build, commit and signed digest it runs
![App in prod](docs/screenshots/14-app-prod.png)

---

## Repository layout

```
.
├── Jenkinsfile                     the pipeline (stages, gates, GitOps promotion, Argo CD wait)
├── app/                            orders-api: FastAPI service, tests, distroless Dockerfile
├── policies/
│   ├── semgrep/                    custom SAST rules (command injection, unsafe YAML, pickle, TLS off, ...)
│   └── conftest/                   OPA/Rego rules for Kubernetes manifests and Dockerfiles
├── gitops/                         seed of the GitOps config repo (Argo CD watches this)
│   ├── bootstrap/root-app.yaml     app of apps
│   ├── apps/                       AppProjects + Applications (dev, prod, guardrails)
│   ├── platform/admission-policies namespaces + ValidatingAdmissionPolicies
│   └── orders-api/                 Kustomize base + dev/prod overlays
├── platform/
│   ├── kind/cluster.yaml           3-node cluster, port mappings
│   ├── argocd/                     upstream v3.6.6 install + hardening/RBAC patches
│   ├── jenkins/controller/         Dockerfile, plugins.txt, casc.yaml (JCasC + Job DSL)
│   ├── jenkins/agent/              agent image with the pinned toolchain
│   └── docker-compose.yml          Gitea, Jenkins controller, Jenkins agent
├── scripts/                        up.sh, down.sh, demo-insecure-change.sh
└── docs/                           PROJECT_EXPLAINED.md, screenshots
```

---

## Run it yourself (about 15 minutes, mostly image pulls)

**Needs:** Docker (8 GB RAM for Docker is comfortable), [kind](https://kind.sigs.k8s.io/) v0.27+, kubectl, git, curl, jq.

```bash
git clone https://github.com/onkar-devworks/devsecops-gitops-pipeline.git
cd devsecops-gitops-pipeline
make up        # kind + registry + Gitea + Argo CD + Jenkins, prints URLs and passwords
```

`make up` (`scripts/up.sh`) is idempotent. It:

1. creates the kind cluster and a local registry on `localhost:5001`, wired into containerd on every node;
2. generates all secrets into `platform/.secrets/` (git-ignored): admin passwords, a cosign key pair, Gitea tokens, an Argo CD API token;
3. starts Gitea, creates the `platform` org, the `orders-api` and `orders-gitops` repos, a write bot (`jenkins-bot`) and a read-only bot (`argocd-reader`), pushes this repo as the source and `gitops/` as the config repo, and adds the push webhook to Argo CD;
4. installs Argo CD v3.6.6, gives it read-only repo credentials, creates the `jenkins` API account token and applies the root app;
5. builds and starts the Jenkins controller and agent, then waits until the agent is online.

Then:

| | URL | Login |
|---|---|---|
| Jenkins | http://localhost:8080 | `admin` / see `make creds` |
| Argo CD | https://localhost:8443 (self-signed) | `admin` / see `make creds` |
| Gitea | http://localhost:3000 | `gitea-admin` / see `make creds` |
| App | http://localhost:8081 (dev), http://localhost:8082 (prod) | after the first green build |

Until the first build, `orders-dev` and `orders-prod` show **Sync failed**. That is the admission policy refusing the placeholder tag in the seed (screenshot above), which is exactly what it is for.

**First build.** Jenkins scans branches every minute; click **orders-api > Scan Multibranch Pipeline Now** to start at once. Approve the prod step from the build page.

**Watch the gates fail.**

```bash
make demo-insecure   # pushes demo/insecure-change with a fake key, shell=True, yaml.load, md5, old deps
```

**Clean up:** `make down` deletes the cluster, containers, volumes and generated secrets.

**Other targets:** `make test` (unit tests), `make policy-test` (Conftest against the rendered manifests and the Dockerfile), `make creds`.

### Behind a proxy or registry mirror

* `ARGOCD_IMAGE=my-mirror/argoproj/argocd:v3.6.6 make up` uses a mirrored copy of the Argo CD image.
* `DOCKER_BUILD_EXTRA_ARGS="--secret id=pipconf,src=/path/pip.conf --secret id=ca,src=/path/ca.crt"` lets image builds use a private package index or a TLS-inspecting proxy. The Dockerfiles mount these as BuildKit secrets, so they never end up in an image layer.
* A `platform/docker-compose.override.yml` (git-ignored) is the place for proxy variables on the agent.

---

## Security gates and what fails the build

| Stage | Tool | Fails the build when |
|---|---|---|
| Unit tests | pytest + Coverage plugin | any test fails, line coverage < 80 % |
| Secrets | Gitleaks | any secret in any commit reachable from `HEAD` |
| SAST | Semgrep (custom rules) | any `ERROR` rule matches |
| SAST | Bandit | any finding of medium severity and confidence or higher |
| SCA | Trivy fs | a HIGH/CRITICAL CVE with a fix in the app's dependencies |
| IaC | Trivy config, Conftest | a HIGH/CRITICAL Dockerfile misconfig, or a policy violation (`:latest`, root user, `curl | sh`, secrets in `ENV`, remote `ADD`) |
| Image | Trivy image | a HIGH/CRITICAL CVE with a fix, or a secret in a layer |
| SBOM | Syft + Trivy sbom | a fixable CRITICAL in the SBOM that gets attested |
| Supply chain | cosign | signature or SBOM attestation does not verify |
| GitOps policy | kubeconform, Conftest | rendered manifests are invalid or break a rule (digest pin, trusted registry, non-root, read-only rootfs, drop ALL, limits, probes, default-deny) |
| Deploy | Argo CD | not Synced + Healthy within 5 min, or the live image is not the digest just signed |
| DAST | OWASP ZAP baseline | any High-risk alert |
| Admission (cluster) | ValidatingAdmissionPolicy, Pod Security | untrusted registry, tag instead of digest, root, writable rootfs, privilege escalation, missing limits |

Unfixed OS CVEs (227 LOW to HIGH in the Debian 13 base at the time of the run) are recorded on every build but do not block: nothing can be done about them until Debian ships a fix, and blocking on them would only teach people to bypass the gate.

---

## Local shortcuts vs production

This is a lab, so some things are simpler than they would be in production. Each one is a deliberate, documented trade-off:

| Here | In production |
|---|---|
| cosign key pair, no transparency log (works offline) | Keyless signing (OIDC → Fulcio) with Rekor, verified at admission by Sigstore policy-controller or Kyverno `verifyImages` |
| Agent uses the host Docker socket | Ephemeral Kubernetes agents with rootless BuildKit or Kaniko |
| Gitea + local registry | GitHub/GitLab + a managed registry (Artifact Registry, ECR, Harbor) |
| Argo CD self-signed TLS on a NodePort | Ingress with cert-manager, SSO via Dex/OIDC |
| Secrets as files from `up.sh` | External Secrets Operator / Vault, short-lived tokens |
| One cluster with two namespaces | Separate clusters per environment, Argo CD managing them remotely |

---

## Related project

[gke-microservices-platform](https://github.com/onkar-devworks/gke-microservices-platform): Terraform for a private GKE cluster, Helm, keyless GitHub Actions, Gateway API. That repo is about **infrastructure on GCP**; this one is about **a secure software supply chain and GitOps delivery**.

## License

MIT
