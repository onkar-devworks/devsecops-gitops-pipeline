// DevSecOps pipeline for orders-api.
//
//   source gates  ->  build  ->  image gates  ->  push + sign + attest  ->  GitOps commit  ->  Argo CD sync  ->  DAST  ->  promote
//
// Every gate fails the build on findings that matter (secrets, ERROR-level SAST, fixable
// HIGH/CRITICAL CVEs, policy violations, a bad signature). All reports are published to
// the build page (Warnings NG + HTML) whether the gate passed or not.

def scanReports = []

pipeline {
  agent { label 'devsecops' }

  options {
    timestamps()
    ansiColor('xterm')
    disableConcurrentBuilds()
    buildDiscarder(logRotator(numToKeepStr: '25'))
    timeout(time: 45, unit: 'MINUTES')
  }

  environment {
    APP            = 'orders-api'
    IMAGE_REPO     = "${env.REGISTRY}/orders-api"           // as the Docker daemon sees the registry
    IMAGE_REPO_INT = "${env.REGISTRY_INTERNAL}/orders-api"  // as the agent container sees it
    REPORTS        = 'reports'
    TRIVY_NO_PROGRESS = 'true'
  }

  stages {
    stage('Checkout') {
      steps {
        checkout scm
        script {
          env.GIT_SHORT = sh(script: 'git rev-parse --short=12 HEAD', returnStdout: true).trim()
          env.IMAGE_TAG = "${env.BUILD_NUMBER}-${env.GIT_SHORT}"
          currentBuild.description = "${env.BRANCH_NAME} @ ${env.GIT_SHORT}"
        }
        sh 'rm -rf "$REPORTS" && mkdir -p "$REPORTS"'
      }
    }

    stage('Unit tests') {
      steps {
        dir('app') {
          sh '''
            python3 -m venv .venv
            .venv/bin/pip install --quiet --disable-pip-version-check -r requirements-dev.txt
            .venv/bin/pytest --junitxml=../reports/junit.xml --cov --cov-report=xml:../reports/coverage.xml --cov-report=term
          '''
        }
      }
      post {
        always {
          junit testResults: 'reports/junit.xml', allowEmptyResults: false
          recordCoverage(tools: [[parser: 'COBERTURA', pattern: 'reports/coverage.xml']],
                         sourceDirectories: [[path: 'app/src']],
                         qualityGates: [[threshold: 80.0, metric: 'LINE', criticality: 'FAILURE']])
        }
      }
    }

    stage('Source security gates') {
      failFast false
      parallel {
        stage('Secrets: Gitleaks') {
          steps {
            // Scans every commit reachable from this build's HEAD, not just the working tree,
            // so a secret that was added and later "deleted" is still caught.
            sh 'gitleaks git --log-opts=HEAD --no-banner --redact --report-format sarif --report-path "$REPORTS/gitleaks.sarif" --exit-code 1 .'
          }
        }
        stage('SAST: Semgrep') {
          steps {
            sh 'semgrep scan --config policies/semgrep --metrics=off --error --sarif --sarif-output="$REPORTS/semgrep.sarif" --text app/src'
          }
        }
        stage('SAST: Bandit') {
          steps {
            sh '''
              bandit -c app/pyproject.toml -r app/src --severity-level medium --confidence-level medium \
                     -f sarif -o "$REPORTS/bandit.sarif" || rc=$?
              bandit -c app/pyproject.toml -r app/src --severity-level medium --confidence-level medium -f screen || true
              exit ${rc:-0}
            '''
          }
        }
        stage('SCA: Trivy dependencies') {
          steps {
            sh '''
              # Full report (all severities) for the build page, then the gate:
              # fixable HIGH/CRITICAL in the app's own dependencies fail the build.
              trivy fs --scanners vuln --pkg-types library --format json -o "$REPORTS/trivy-deps.json" app/
              trivy fs --scanners vuln --pkg-types library --skip-db-update \
                --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 app/
            '''
          }
        }
        stage('IaC: Dockerfile policy') {
          steps {
            sh '''
              trivy config --format json -o "$REPORTS/trivy-dockerfile.json" app/
              trivy config --skip-check-update --severity HIGH,CRITICAL --exit-code 1 app/
              conftest test --parser dockerfile --policy policies/conftest --namespace dockerfile app/Dockerfile
            '''
          }
        }
      }
    }

    stage('Build image') {
      steps {
        sh '''
          docker buildx build --load ${DOCKER_BUILD_EXTRA_ARGS:-} \
            --build-arg GIT_COMMIT="$GIT_COMMIT" --build-arg APP_VERSION="$IMAGE_TAG" \
            --label org.opencontainers.image.created="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            -t "$IMAGE_REPO:$IMAGE_TAG" app/
        '''
      }
    }

    stage('Image security gates') {
      failFast false
      parallel {
        stage('Trivy image scan') {
          steps {
            sh '''
              trivy image --scanners vuln,secret --format json -o "$REPORTS/trivy-image.json" "$IMAGE_REPO:$IMAGE_TAG"
              trivy convert --format template --template @/opt/trivy/contrib/html.tpl -o "$REPORTS/trivy-image.html" "$REPORTS/trivy-image.json"
              # Gate: nothing HIGH/CRITICAL that already has a fix. Unfixed OS CVEs stay
              # visible in the report and the Warnings view, but don't block a release.
              trivy image --scanners vuln,secret --skip-db-update --severity HIGH,CRITICAL --ignore-unfixed \
                --exit-code 1 "$IMAGE_REPO:$IMAGE_TAG"
            '''
          }
        }
        stage('SBOM: Syft') {
          steps {
            sh '''
              syft scan "docker:$IMAGE_REPO:$IMAGE_TAG" --quiet \
                -o cyclonedx-json="$REPORTS/sbom.cdx.json" -o spdx-json="$REPORTS/sbom.spdx.json" -o table
              # Second opinion: scan the SBOM itself, the same artifact that gets attested.
              trivy sbom --severity CRITICAL --ignore-unfixed --exit-code 1 "$REPORTS/sbom.cdx.json"
            '''
          }
        }
      }
    }

    stage('Push, sign & attest') {
      steps {
        withCredentials([file(credentialsId: 'cosign-key', variable: 'COSIGN_KEY'),
                         file(credentialsId: 'cosign-pub', variable: 'COSIGN_PUB'),
                         string(credentialsId: 'cosign-password', variable: 'COSIGN_PASSWORD')]) {
          sh '''
            docker push --quiet "$IMAGE_REPO:$IMAGE_TAG"
            DIGEST="$(docker inspect --format '{{index .RepoDigests 0}}' "$IMAGE_REPO:$IMAGE_TAG" | cut -d@ -f2)"
            echo "$DIGEST" > "$REPORTS/image-digest.txt"
            REF="$IMAGE_REPO_INT@$DIGEST"

            # Key-based signing for the local, offline setup. In production use keyless
            # (OIDC + Fulcio) and keep the Rekor transparency log on.
            cosign sign --yes --key "$COSIGN_KEY" --use-signing-config=false --tlog-upload=false --allow-http-registry \
              -a "git.commit=$GIT_COMMIT" -a "jenkins.build=$BUILD_URL" "$REF"
            cosign attest --yes --key "$COSIGN_KEY" --use-signing-config=false --tlog-upload=false --allow-http-registry \
              --type cyclonedx --predicate "$REPORTS/sbom.cdx.json" "$REF"

            # Gate: only a verified signature + SBOM attestation may be promoted.
            cosign verify --key "$COSIGN_PUB" --insecure-ignore-tlog --allow-http-registry "$REF" | jq . > "$REPORTS/cosign-verify.json"
            cosign verify-attestation --key "$COSIGN_PUB" --insecure-ignore-tlog --allow-http-registry \
              --type cyclonedx "$REF" > /dev/null
            cosign tree --allow-http-registry "$REF" | tee "$REPORTS/cosign-tree.txt"
            echo "signed and verified: $REF"
          '''
        }
        script { env.IMAGE_DIGEST = readFile("${env.REPORTS}/image-digest.txt").trim() }
      }
    }

    stage('Deploy to dev (GitOps)') {
      when { branch 'main' }
      steps {
        script { gitopsPromote('dev') }
      }
    }

    stage('Argo CD sync: dev') {
      when { branch 'main' }
      steps {
        script { waitForArgo('orders-dev') }
        sh 'curl -fsS "$APP_URL_DEV/version" | jq .'
      }
    }

    stage('DAST: OWASP ZAP baseline') {
      when { branch 'main' }
      steps {
        sh '''
          name="zap-$BUILD_TAG"
          # Runs as a sibling container on the kind network; reports are copied out afterwards.
          docker run --name "$name" --network kind zaproxy/zap-stable:2.17.1 bash -c \
            "mkdir -p /zap/wrk && zap-baseline.py -t '$APP_URL_DEV' -I -j -r zap-report.html -J zap-report.json" \
            || true
          docker cp "$name:/zap/wrk/zap-report.html" "$REPORTS/zap-report.html" || true
          docker cp "$name:/zap/wrk/zap-report.json" "$REPORTS/zap-report.json" || true
          docker rm -f "$name" > /dev/null
          # Fail only on High-risk alerts (riskcode 3); Medium/Low are published for triage.
          high=$(jq '[.site[].alerts[] | select(.riskcode == "3")] | length' "$REPORTS/zap-report.json")
          echo "ZAP high-risk alerts: $high"
          test "$high" -eq 0
        '''
      }
    }

    stage('Promote to prod') {
      when { branch 'main' }
      steps {
        timeout(time: 30, unit: 'MINUTES') {
          input message: "Promote ${env.IMAGE_TAG} (${env.IMAGE_DIGEST.take(19)}...) to prod?", ok: 'Promote'
        }
        script {
          gitopsPromote('prod')
          waitForArgo('orders-prod')
        }
        sh 'curl -fsS "$APP_URL_PROD/version" | jq .'
      }
    }
  }

  post {
    always {
      // One result per scanner on the build page, kept even when a gate failed.
      recordIssues(
        enabledForFailure: true, aggregatingResults: false, skipPublishingChecks: true,
        tools: [
          sarif(id: 'gitleaks', name: 'Gitleaks (secrets)', pattern: 'reports/gitleaks.sarif'),
          sarif(id: 'semgrep', name: 'Semgrep (SAST)', pattern: 'reports/semgrep.sarif'),
          sarif(id: 'bandit', name: 'Bandit (SAST)', pattern: 'reports/bandit.sarif'),
          trivy(id: 'trivy-deps', name: 'Trivy (dependencies)', pattern: 'reports/trivy-deps.json'),
          trivy(id: 'trivy-image', name: 'Trivy (image)', pattern: 'reports/trivy-image.json'),
        ]
      )
      publishHTML(target: [reportName: 'Security reports', reportDir: 'reports',
                           reportFiles: 'trivy-image.html,zap-report.html',
                           reportTitles: 'Trivy image,OWASP ZAP', allowMissing: true,
                           alwaysLinkToLastBuild: true, keepAll: true])
      archiveArtifacts artifacts: 'reports/**', allowEmptyArchive: true, fingerprint: true
    }
    success {
      echo "Delivered ${env.IMAGE_REPO}@${env.IMAGE_DIGEST}"
    }
  }
}

// Writes the signed digest into an environment overlay of the GitOps repo, renders the
// result, checks it against the policies, and pushes. Argo CD does the actual deploy.
def gitopsPromote(String envName) {
  withCredentials([usernamePassword(credentialsId: 'gitea', usernameVariable: 'GIT_USER', passwordVariable: 'GIT_TOKEN')]) {
    withEnv(["ENV_NAME=${envName}"]) {
      sh '''
        rm -rf gitops-repo
        git -c credential.helper='!f() { echo username=$GIT_USER; echo password=$GIT_TOKEN; }; f' \
            clone --quiet --depth 1 "$GITOPS_REPO" gitops-repo
        cd gitops-repo/orders-api/overlays/$ENV_NAME
        kustomize edit set image "orders-api=$REGISTRY/orders-api@$IMAGE_DIGEST"
        cat > build.env <<EOT
APP_VERSION=$IMAGE_TAG
GIT_COMMIT=$GIT_COMMIT
APP_IMAGE=$REGISTRY/orders-api@$IMAGE_DIGEST
EOT
        # Policy gate on exactly what Argo CD will apply.
        kustomize build . > /tmp/rendered-$ENV_NAME.yaml
        kubeconform -strict -summary -kubernetes-version 1.37.0 -ignore-missing-schemas /tmp/rendered-$ENV_NAME.yaml
        conftest test --policy "$WORKSPACE/policies/conftest" --namespace kubernetes --all-namespaces=false /tmp/rendered-$ENV_NAME.yaml
        cp /tmp/rendered-$ENV_NAME.yaml "$WORKSPACE/$REPORTS/rendered-$ENV_NAME.yaml"

        cd "$WORKSPACE/gitops-repo"
        git add -A
        if git diff --cached --quiet; then echo "no change for $ENV_NAME"; exit 0; fi
        git -c user.name="Jenkins" -c user.email="jenkins@devsecops.local" commit --quiet \
            -m "deploy($ENV_NAME): orders-api $IMAGE_TAG" \
            -m "image: $REGISTRY/orders-api@$IMAGE_DIGEST" -m "source: $GIT_COMMIT" -m "build: $BUILD_URL"
        git -c credential.helper='!f() { echo username=$GIT_USER; echo password=$GIT_TOKEN; }; f' push --quiet origin HEAD:main
        git log --oneline -1
      '''
    }
  }
}

// Waits until Argo CD reports the app Synced + Healthy on the image we just committed.
def waitForArgo(String app) {
  withCredentials([string(credentialsId: 'argocd-token', variable: 'ARGOCD_AUTH_TOKEN')]) {
    withEnv(["ARGO_APP=${app}"]) {
      sh '''
        ARGS="--server $ARGOCD_SERVER --insecure --grpc-web"
        # The Gitea webhook normally triggers the refresh; ask explicitly so the build never waits on polling.
        argocd app get "$ARGO_APP" $ARGS --refresh > /dev/null
        argocd app wait "$ARGO_APP" $ARGS --sync --health --timeout 300
        # Prove the live Deployment runs exactly the digest this build signed.
        live=$(argocd app manifests "$ARGO_APP" $ARGS --source live | grep -E '^[[:space:]]+image:' | sort -u)
        echo "live: $live"
        echo "$live" | grep -q "$IMAGE_DIGEST"
        argocd app get "$ARGO_APP" $ARGS
      '''
    }
  }
}
