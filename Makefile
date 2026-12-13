.DEFAULT_GOAL := help
SHELL := /bin/bash

help: ## Show targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*## "}{printf "  \033[36m%-16s\033[0m %s\n",$$1,$$2}'

up: ## Create the lab: kind + registry + Gitea + Argo CD + Jenkins
	./scripts/up.sh

down: ## Delete the lab, its volumes and generated secrets
	./scripts/down.sh

demo-insecure: ## Push a deliberately insecure branch and watch the gates fail
	./scripts/demo-insecure-change.sh

creds: ## Print local URLs and credentials
	@echo "Jenkins  http://localhost:8080   admin / $$(cat platform/.secrets/jenkins_admin_password)"
	@echo "Argo CD  https://localhost:8443  admin / $$(cat platform/.secrets/argocd_admin_password)"
	@echo "Gitea    http://localhost:3000   gitea-admin / $$(cat platform/.secrets/gitea_admin_password)"

test: ## Run the app's unit tests locally
	cd app && python3 -m venv .venv && .venv/bin/pip install -q -r requirements-dev.txt && .venv/bin/pytest --cov

policy-test: ## Check the rendered manifests and the Dockerfile against the Conftest policies
	@# The seed overlay has no build yet, so stand in a placeholder digest for the image.
	kubectl kustomize gitops/orders-api/overlays/dev | sed 's#orders-api:bootstrap#orders-api@sha256:$(shell printf '0%.0s' $$(seq 64))#' | docker run --rm -i -v $$PWD:/w -w /w openpolicyagent/conftest:v0.71.1 test --policy policies/conftest --namespace kubernetes -
	docker run --rm -v $$PWD:/w -w /w openpolicyagent/conftest:v0.71.1 test --parser dockerfile --policy policies/conftest --namespace dockerfile app/Dockerfile

.PHONY: help up down demo-insecure creds test policy-test
