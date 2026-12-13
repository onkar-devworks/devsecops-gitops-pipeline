# syntax=docker/dockerfile:1.7
#
# orders-api image
# - Build stage installs pinned dependencies into an isolated prefix.
# - Runtime is distroless (no shell, no package manager) and runs as UID 65532.
# The Python minor version must match between the two stages (distroless debian13 = 3.13).

ARG PYTHON_BUILD_IMAGE=python:3.13-slim-trixie
ARG RUNTIME_IMAGE=gcr.io/distroless/python3-debian13:nonroot

FROM ${PYTHON_BUILD_IMAGE} AS build
ENV PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_NO_CACHE_DIR=1 PYTHONDONTWRITEBYTECODE=1
WORKDIR /build
COPY requirements.txt .
# Optional build secrets, for a private package index or a TLS-inspecting corporate proxy:
#   docker build --secret id=pipconf,src=pip.conf --secret id=ca,src=ca.crt .
RUN --mount=type=secret,id=pipconf,target=/etc/pip.conf,required=false \
    --mount=type=secret,id=ca,target=/etc/ssl/certs/extra-ca.crt,required=false \
    pip install --prefix=/install --no-compile -r requirements.txt
COPY src/ /install/app/

FROM ${RUNTIME_IMAGE}
ARG GIT_COMMIT=unknown
ARG APP_VERSION=dev
LABEL org.opencontainers.image.title="orders-api" \
      org.opencontainers.image.source="https://github.com/onkar-devworks/devsecops-gitops-pipeline" \
      org.opencontainers.image.revision="${GIT_COMMIT}" \
      org.opencontainers.image.version="${APP_VERSION}"
ENV PYTHONPATH=/app:/usr/local/lib/python3.13/site-packages \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    GIT_COMMIT=${GIT_COMMIT} \
    APP_VERSION=${APP_VERSION} \
    PORT=8080
COPY --from=build /install/lib/python3.13/site-packages /usr/local/lib/python3.13/site-packages
COPY --from=build /install/app /app
USER 65532:65532
EXPOSE 8080
HEALTHCHECK NONE
ENTRYPOINT ["python3", "-m", "orders_api"]
