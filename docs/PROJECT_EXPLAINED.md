# The project, explained

This guide explains the whole project in plain language: what problem it solves, how a change travels from a `git push` to production, what every tool does and why it is there, and the design decisions behind it. It ends with questions you are likely to be asked about it in an interview, with short answers.

---

## 1. The one-minute pitch

> "I built a DevSecOps pipeline where Jenkins does CI and security, and Argo CD does delivery through GitOps. Every change goes through secrets scanning, SAST, dependency scanning, Dockerfile policy checks, unit tests and an image scan. If it passes, the image gets an SBOM, is signed with cosign, and the signature is verified. Jenkins then commits the signed image *digest* to a separate GitOps repo and never touches the cluster. Argo CD syncs that commit. After deploy, OWASP ZAP scans the live app, and a human approves the same digest for prod. On the cluster side, Kubernetes admission policies reject any image that is not from our registry and pinned by digest, or any pod that runs as root. Everything runs locally on kind, configured as code, and I can show a branch with a leaked key and vulnerable dependencies being blocked by four gates at once."

---

## 2. The problem it solves

A normal CI/CD pipeline answers "does it build and pass tests?". A DevSecOps pipeline also answers:

* **Is anything secret leaking?** (keys and tokens committed to Git)
* **Is the code itself unsafe?** (command injection, unsafe deserialisation, weak crypto)
* **Are the libraries we depend on vulnerable?**
* **Is the container image built safely, and is it vulnerable?**
* **Can we prove what is running?** (which commit, which build, which dependencies, signed by whom)
* **Can someone bypass the pipeline?** (deploy by hand, use another image)

The approach is called **shift left**: catch problems as early and as cheaply as possible, in the pipeline, instead of in production. But you also **defend in depth**: the cluster enforces the most important rules again, in case the pipeline is bypassed.

---

## 3. The pieces

| Piece | What it is here | Why |
|---|---|---|
| **orders-api** (`app/`) | A small Python FastAPI service with an in-memory order store, health checks, Prometheus metrics, a `/version` endpoint and security headers | Small on purpose, so the focus stays on the pipeline. `/version` lets you prove which build is live |
| **Gitea** | A self-hosted Git server in Docker with two repos: `orders-api` (source) and `orders-gitops` (deployment config) | Stands in for GitHub/GitLab so the whole lab runs offline and reproducibly |
| **Jenkins controller** | Jenkins 2.516, configured fully as code (JCasC + Job DSL). Zero executors | The controller only orchestrates. Running builds on the controller is a security risk |
| **Jenkins agent** | A container with every tool pinned: Trivy, Gitleaks, Semgrep, Bandit, Syft, cosign, Conftest, kubeconform, kustomize, argocd CLI, Docker CLI | Builds are reproducible because tool versions don't drift |
| **Local registry** | `registry:3` on `localhost:5001` | Stores images, signatures and SBOM attestations |
| **kind cluster** | Kubernetes v1.37, 1 control plane + 2 workers | A real multi-node cluster, so PDBs, topology spread and NetworkPolicies mean something |
| **Argo CD** | v3.6.6, installed from the upstream manifest with hardening patches | The only thing allowed to change the cluster |
| **Admission policies** | Kubernetes-native `ValidatingAdmissionPolicy` written in CEL, plus Pod Security Admission | The last line of defence, inside the API server |

---

## 4. The flow, end to end

### Step 0. A developer pushes code

The developer pushes to a branch in `platform/orders-api`. Jenkins' **multibranch pipeline** discovers every branch (it scans every minute) and runs the `Jenkinsfile` from that branch. Feature branches run all the checks; only `main` deploys.

### Step 1. Checkout and unit tests

The pipeline checks out the code and tags the build as `<build number>-<12-char commit>`, for example `8-0d8ca4a3a10c`. Unit tests run with pytest. Results go to the JUnit plugin and coverage to the Coverage plugin, which has a **quality gate: line coverage under 80 % fails the build**.

### Step 2. Source security gates (in parallel)

Five checks run at the same time, and `failFast false` means all of them finish even if one fails. You see *every* problem at once, not just the first.

* **Gitleaks (secrets).** Scans every commit reachable from `HEAD`, not just the current files. This matters: if someone commits a key and deletes it in the next commit, the key is still in Git history and still leaked. `--redact` keeps the secret out of the logs.
* **Semgrep (SAST).** Runs *our own* rules from `policies/semgrep/`: `shell=True`, `os.system`, `yaml.load` without SafeLoader, `pickle`, `eval/exec`, TLS verification disabled, SQL built with string formatting, MD5/SHA1, FastAPI debug mode. Keeping rules in the repo means they are versioned, reviewed and work offline.
* **Bandit (SAST).** The standard Python security linter, as a second opinion. The one accepted finding (listening on `0.0.0.0`, which a container must do) is suppressed with a `# nosec B104` and a comment explaining why. A suppression always needs a reason.
* **Trivy fs (SCA, software composition analysis).** Checks `requirements.txt` against known CVEs. The full report is saved; the **gate fails on HIGH or CRITICAL CVEs that have a fix**.
* **Trivy config + Conftest (IaC).** Trivy checks the Dockerfile for misconfigurations. Conftest runs our Rego policies: no `:latest` base images, must switch to a non-root `USER`, no `ADD` from a URL, no `curl | sh`, no secrets in `ENV`.

All results are published as **SARIF** or Trivy JSON to the **Warnings Next Generation** plugin, so each scanner gets its own findings page and trend chart.

### Step 3. Build the image

`docker buildx build` with a two-stage Dockerfile:

* the build stage installs pinned dependencies into a separate prefix;
* the runtime stage is **distroless** (`gcr.io/distroless/python3-debian13:nonroot`): no shell, no package manager, runs as UID 65532.

Fewer packages means fewer CVEs and nothing for an attacker to use. A private package index or corporate CA is passed as a **BuildKit secret**, so it never ends up in a layer.

### Step 4. Image security gates

* **Trivy image** scans the built image for OS and library CVEs and for secrets baked into layers. Gate: fixable HIGH/CRITICAL. An HTML report is published to the build page.
* **Syft** generates an **SBOM** (software bill of materials, the full list of what is inside the image) in CycloneDX and SPDX. Trivy then scans the SBOM itself, which is the same artifact that gets attested in the next step.

**Why "fixable" only?** At the time of the run the Debian base had 227 unfixed CVEs (mostly LOW/MEDIUM). Nobody can fix those until Debian ships a patch. Blocking on them would stop every release, and people would start bypassing the gate. They stay visible in the report; they just don't block.

### Step 5. Push, sign, attest, verify

1. Push the image and read back its **digest** (`sha256:...`), the immutable content hash. A tag like `v1` can be moved; a digest cannot.
2. **cosign sign** the digest, with annotations for the Git commit and the Jenkins build URL.
3. **cosign attest** the CycloneDX SBOM: a signed statement "this SBOM describes this image".
4. **cosign verify** and **verify-attestation** with the public key. If verification fails, nothing is promoted.
5. `cosign tree` shows the signature and SBOM stored next to the image as **OCI referrers**.

### Step 6. Deploy to dev, the GitOps way

Jenkins clones the **GitOps repo**, not the cluster:

1. `kustomize edit set image orders-api=localhost:5001/orders-api@sha256:...` in `orders-api/overlays/dev`;
2. writes `build.env` (version, commit, image), which becomes a ConfigMap the app shows on `/version`;
3. renders the overlay and runs **kubeconform** (schema check) and **Conftest** (our Kubernetes policies) on *exactly what Argo CD will apply*;
4. commits `deploy(dev): orders-api 8-0d8ca4a3a10c` with the digest, source commit and build URL in the message, and pushes.

That commit is the deployment. Rolling back is `git revert`.

### Step 7. Argo CD syncs

Gitea sends a webhook to Argo CD, which syncs immediately (polling every 60 s is the fallback). Jenkins runs `argocd app wait --sync --health` using an API token for a dedicated `jenkins` account that can only `get` and `sync` apps in the `orders` project. It then reads the **live** manifests and checks that the running image is the digest it just signed.

### Step 8. DAST with OWASP ZAP

ZAP's baseline scan crawls the deployed dev app and checks it from the outside: security headers, cookies, information leaks and so on. In the recorded run: **61 checks passed, 1 warning** (CSP allows inline styles for the status page), **0 high-risk alerts**. A high-risk alert fails the build.

### Step 9. Promote to prod

A Jenkins `input` step asks a human to approve, and shows the digest. On approval, the **same digest** is written to `overlays/prod` and Argo CD rolls it out to `orders-prod` (3 replicas spread over both workers). Prod never gets a rebuilt image: what was tested is exactly what ships.

### Step 10. The cluster checks everything again

Even if someone skips the pipeline and runs `kubectl apply`, two layers inside the API server apply to the `orders-*` namespaces:

* **ValidatingAdmissionPolicy** (`gitops/platform/admission-policies/`), written in CEL, built into Kubernetes, no extra controller:
  * images must come from `localhost:5001/` and be **pinned by digest**;
  * `runAsNonRoot`, no `hostNetwork`, no privilege escalation, read-only root filesystem, drop ALL capabilities, not privileged;
  * CPU and memory limits are required.
* **Pod Security Admission** at the `restricted` level.

You can see this in the screenshot taken before the first build: the seed config used a tag, and Argo CD reported *"images must be pinned by digest"*.

---

## 5. GitOps design

* **Two repos.** Source code and deployment config live in separate repositories. The app repo's history stays clean, permissions are separate (developers write code; only the pipeline writes deploys), and there are no CI loops caused by the pipeline committing to the repo it builds from.
* **App of apps.** One `root` Application points at `apps/`, which holds the other Applications and the AppProjects. Adding an environment is a pull request.
* **AppProjects as security boundaries.** `orders` may deploy only from the GitOps repo, only into `orders-dev` and `orders-prod`, only a whitelist of namespaced kinds, and **no cluster-scoped resources at all**. Namespaces and admission policies belong to a separate `platform` project, so an app change can never weaken its own guardrails.
* **Auto-sync with prune and self-heal.** If someone edits a resource by hand, Argo CD puts it back. Git is the single source of truth.
* **Least-privilege access.** Argo CD reads the GitOps repo with a read-only bot. Jenkins writes it with another bot. Jenkins' Argo CD token can only read and sync.

---

## 6. Jenkins design

* **Configuration as code.** `casc.yaml` defines security realm, matrix authorisation, the agent node, global variables, credentials (read from mounted secret files, never written in the YAML) and the job itself via Job DSL. Rebuild the container and you get the same Jenkins.
* **No builds on the controller** (`numExecutors: 0`). The agent connects over **WebSocket**, so no extra TCP port (50000) is opened.
* **Pinned toolchain.** The agent image copies each tool from its project's official image at a fixed version. No `curl | sh` at build time.
* **Declarative pipeline.** Parallel stages, `post { always { ... } }` so reports are published even when a gate fails, `when { branch 'main' }` so only `main` deploys, `timeout`, `disableConcurrentBuilds`, `buildDiscarder`.
* **Credentials binding.** The cosign key, its password and tokens are bound only inside the steps that need them and are masked in logs.

---

## 7. Kubernetes manifests: hardening checklist

`gitops/orders-api/base/` shows what a hardened workload looks like:

* non-root user and group, `seccompProfile: RuntimeDefault`;
* `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true` (with a small `emptyDir` for `/tmp`), capabilities `drop: [ALL]`;
* `automountServiceAccountToken: false`: the app doesn't call the Kubernetes API, so it gets no token;
* requests and limits, readiness and liveness probes;
* rolling updates with `maxUnavailable: 0`, a PodDisruptionBudget and topology spread across nodes;
* a **default-deny NetworkPolicy** for all ingress and egress, then an allow rule for HTTP in and DNS out only.

---

## 8. Things that went wrong while building it (good interview stories)

* **The admission policy blocked the first deploy.** The seed config used a placeholder tag, and the `trusted-images` policy refused it. That is the policy working as intended, and it is why the README says the apps show *Sync failed* until the first build.
* **Gitleaks flagged a branch I wasn't building.** Jenkins' checkout fetches all branches, and Gitleaks scanned all refs by default, so `main` failed because of a secret on the demo branch. Fix: `--log-opts=HEAD`, so each build scans only the history it actually contains.
* **cosign v3 changed its defaults.** Signing with `--tlog-upload=false` failed because v3 uses a signing config by default. For the offline lab, `--use-signing-config=false` is needed; in production you'd keep the transparency log and use keyless signing.
* **`trivy convert` can't filter by severity.** The first version tried to gate on a converted report. Now each scan writes a full JSON report for visibility, then a second, cached run applies the gate.
* **Bandit `# nosec` on a multi-line call is ignored.** Moving the value to its own line (`LISTEN_ADDR = "0.0.0.0"  # nosec B104`) with a reason fixed it.
* **Secret file permissions.** Compose secrets keep host permissions, so `0600` root-owned files were unreadable by Jenkins (UID 1000). The secrets directory is `0700` and the files are `0644` inside it.

---

## 9. Likely interview questions

**Why Jenkins *and* Argo CD? Isn't one enough?**
They do different jobs. Jenkins is good at running steps: build, test, scan, sign. Argo CD is good at continuously making the cluster match Git. Splitting them means CI never needs cluster credentials, every deploy is a reviewed, revertible Git commit, and drift is corrected automatically.

**What is GitOps?**
The desired state of the system is declared in Git. An agent in the cluster (Argo CD) pulls that state and reconciles the cluster to it. Changes happen through commits, so you get history, review and rollback for free.

**Push vs pull deployment?**
Push: CI runs `kubectl apply`/`helm upgrade` with cluster credentials. Pull: something in the cluster pulls from Git. Pull is safer, because there are no cluster credentials in CI, and it self-heals drift.

**Why deploy by digest instead of tag?**
Tags are mutable: `v1` today may be a different image tomorrow. A digest is a content hash. The signature, the SBOM, the scan results and the deployment all refer to exactly the same bytes.

**What does cosign signing prove?**
That this exact image digest was produced and approved by the holder of the signing key (our pipeline) and hasn't been changed since. The SBOM attestation adds a signed record of what is inside it.

**What is an SBOM and why do you need one?**
A list of every package and version inside the image. When a new CVE like Log4Shell is published, you can answer "are we affected, and where?" in minutes by searching SBOMs, without rebuilding anything.

**SAST vs SCA vs DAST?**
SAST reads your source code for unsafe patterns (Semgrep, Bandit). SCA checks third-party dependencies for known CVEs (Trivy). DAST attacks the running app from outside (ZAP). They find different classes of problems.

**How do you avoid alert fatigue?**
Gate only on what is actionable: secrets, ERROR-level SAST, and HIGH/CRITICAL CVEs *that have a fix*. Everything else is reported and trended, not blocking. Suppressions need a written reason in the code.

**What if someone bypasses the pipeline?**
The cluster's admission policies reject images not from the trusted registry, not pinned by digest, or running as root. Argo CD self-heal reverts manual changes. And Argo CD's AppProjects stop an app from deploying anywhere else.

**Why ValidatingAdmissionPolicy instead of Kyverno or OPA Gatekeeper?**
It is built into Kubernetes (GA since 1.30), so there is no extra controller to run, upgrade or secure. For signature verification at admission you'd still add Sigstore policy-controller or Kyverno `verifyImages`, which is listed as the production step.

**How would you roll back?**
`git revert` the deploy commit in the GitOps repo, or use Argo CD's history and rollback to a previous synced revision. Either way the old signed digest comes back.

**How are secrets handled?**
Generated at setup, stored outside Git, mounted into containers as files, loaded into Jenkins credentials by JCasC, bound into single steps and masked in logs. In production: Vault or External Secrets Operator with short-lived credentials.

**What would you change for production?**
Keyless cosign with Rekor and admission-time signature verification; ephemeral Kubernetes build agents with rootless BuildKit instead of the Docker socket; a managed Git and registry; SSO for Argo CD and Jenkins; separate clusters per environment; secrets from Vault; Renovate or Dependabot to keep pins current.

---

## 10. Numbers from the recorded run

| | |
|---|---|
| Green build (`main #8`) | 2 min 17 s, including a manual approval and two Argo CD syncs |
| Unit tests | 10 passed, 93 % line coverage |
| Conftest | 6/6 Dockerfile rules, 77/77 Kubernetes checks passed |
| Fixable HIGH/CRITICAL CVEs in the image | 0 (227 unfixed OS CVEs tracked, not blocking) |
| OWASP ZAP | 61 passed, 1 warning, 0 high risk |
| Insecure branch (`demo/insecure-change #3`) | blocked by Gitleaks (2 leaks), Semgrep (3), Bandit (3) and Trivy (7 HIGH CVEs) |
