# syntax=docker/dockerfile:1.7
#
# Jenkins inbound agent with the whole DevSecOps toolchain baked in, every tool pinned.
# Binaries are copied from each project's official image, so there are no curl | sh installs.
ARG ARGOCD_IMAGE=quay.io/argoproj/argocd:v3.6.6

FROM aquasec/trivy:0.77.0 AS trivy
FROM zricethezav/gitleaks:v8.30.1 AS gitleaks
FROM anchore/syft:v1.57.2 AS syft
FROM gcr.io/projectsigstore/cosign:v3.1.6 AS cosign
FROM openpolicyagent/conftest:v0.71.1 AS conftest
FROM alpine/k8s:1.37.4 AS k8stools
FROM docker:29-cli AS dockercli
FROM jenkins/inbound-agent:latest-jdk21 AS inbound
FROM ${ARGOCD_IMAGE} AS argocd

FROM eclipse-temurin:21-jre-noble
ARG SEMGREP_VERSION=1.189.0
ARG BANDIT_VERSION=1.9.4
USER root
# Optional extra CA (TLS-inspecting corporate proxy). Proxy settings, if any, come in
# through the standard HTTPS_PROXY build arg. apt is switched to HTTPS sources.
RUN --mount=type=secret,id=ca,target=/tmp/extra-ca.crt,required=false \
    if [ -s /tmp/extra-ca.crt ]; then cp /tmp/extra-ca.crt /usr/local/share/ca-certificates/extra-ca.crt && update-ca-certificates; fi && \
    sed -i 's#http://#https://#g' /etc/apt/sources.list.d/ubuntu.sources && \
    apt-get update && \
    apt-get install -y --no-install-recommends git python3 python3-venv jq curl unzip && \
    rm -rf /var/lib/apt/lists/*

# Python security tools live in their own venv, separate from the app's deps.
RUN --mount=type=secret,id=ca,target=/tmp/extra-ca.crt,required=false \
    if [ -s /tmp/extra-ca.crt ]; then export PIP_CERT=/etc/ssl/certs/ca-certificates.crt; fi && \
    python3 -m venv /opt/sectools && \
    /opt/sectools/bin/pip install --no-cache-dir "semgrep==${SEMGREP_VERSION}" "bandit[sarif,toml]==${BANDIT_VERSION}" && \
    ln -s /opt/sectools/bin/semgrep /opt/sectools/bin/bandit /usr/local/bin/

COPY --from=trivy    /usr/local/bin/trivy /usr/local/bin/trivy
COPY --from=trivy    /contrib /opt/trivy/contrib
COPY --from=gitleaks /usr/bin/gitleaks /usr/local/bin/gitleaks
COPY --from=syft     /syft /usr/local/bin/syft
COPY --from=cosign   /ko-app/cosign /usr/local/bin/cosign
COPY --from=conftest /usr/local/bin/conftest /usr/local/bin/conftest
COPY --from=k8stools /usr/bin/kubectl /usr/bin/kustomize /usr/bin/kubeconform /usr/local/bin/
COPY --from=dockercli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=dockercli /usr/local/libexec/docker/cli-plugins/docker-buildx /usr/local/libexec/docker/cli-plugins/docker-buildx
COPY --from=argocd   /usr/local/bin/argocd /usr/local/bin/argocd
COPY --from=inbound  /usr/share/jenkins/agent.jar /usr/share/jenkins/agent.jar
COPY --from=inbound  /usr/local/bin/jenkins-agent /usr/local/bin/jenkins-agent
COPY entrypoint.sh /usr/local/bin/agent-entrypoint.sh

RUN userdel -r ubuntu 2>/dev/null || true && \
    groupadd -g 1000 jenkins && useradd -m -u 1000 -g 1000 -d /home/jenkins jenkins && \
    mkdir -p /home/jenkins/agent /home/jenkins/.cache/trivy && chown -R jenkins:jenkins /home/jenkins && \
    trivy --version && gitleaks version && syft version && cosign version && conftest --version && \
    kubectl version --client && kustomize version && kubeconform -v && argocd version --client --short && \
    semgrep --version && bandit --version

ENV TRIVY_CACHE_DIR=/home/jenkins/.cache/trivy \
    TRIVY_DISABLE_VEX_NOTICE=true \
    SEMGREP_SEND_METRICS=off \
    SEMGREP_ENABLE_VERSION_CHECK=0
USER jenkins
WORKDIR /home/jenkins
ENTRYPOINT ["/usr/local/bin/agent-entrypoint.sh"]
