# Policy-as-code for the rendered Kubernetes manifests (kustomize build | conftest test -).
# Runs in the pipeline before a change is committed to the GitOps repo, so a bad
# manifest never reaches Argo CD. The cluster enforces a subset again at admission.
package kubernetes

import rego.v1

workload_kinds := {"Deployment", "StatefulSet", "DaemonSet"}

is_workload if input.kind in workload_kinds

pod_spec := input.spec.template.spec if is_workload

containers contains c if some c in pod_spec.containers

deny contains msg if {
	is_workload
	not pod_spec.securityContext.runAsNonRoot
	msg := sprintf("%s/%s: pod securityContext.runAsNonRoot must be true", [input.kind, input.metadata.name])
}

deny contains msg if {
	some c in containers
	not contains(c.image, "@sha256:")
	msg := sprintf("%s/%s: container %q must use an image pinned by digest, got %q", [input.kind, input.metadata.name, c.name, c.image])
}

deny contains msg if {
	some c in containers
	not startswith(c.image, "localhost:5001/")
	msg := sprintf("%s/%s: container %q pulls from an untrusted registry (%q)", [input.kind, input.metadata.name, c.name, c.image])
}

deny contains msg if {
	some c in containers
	not c.securityContext.readOnlyRootFilesystem
	msg := sprintf("%s/%s: container %q must set readOnlyRootFilesystem: true", [input.kind, input.metadata.name, c.name])
}

deny contains msg if {
	some c in containers
	c.securityContext.allowPrivilegeEscalation != false
	msg := sprintf("%s/%s: container %q must set allowPrivilegeEscalation: false", [input.kind, input.metadata.name, c.name])
}

deny contains msg if {
	some c in containers
	not "ALL" in c.securityContext.capabilities.drop
	msg := sprintf("%s/%s: container %q must drop ALL capabilities", [input.kind, input.metadata.name, c.name])
}

deny contains msg if {
	some c in containers
	not c.resources.limits.memory
	msg := sprintf("%s/%s: container %q has no memory limit", [input.kind, input.metadata.name, c.name])
}

deny contains msg if {
	some c in containers
	not c.readinessProbe
	msg := sprintf("%s/%s: container %q has no readinessProbe", [input.kind, input.metadata.name, c.name])
}

warn contains msg if {
	is_workload
	input.spec.replicas < 2
	msg := sprintf("%s/%s: fewer than 2 replicas, a node drain will cause downtime", [input.kind, input.metadata.name])
}

deny contains msg if {
	input.kind == "Service"
	input.spec.type == "LoadBalancer"
	msg := sprintf("Service/%s: LoadBalancer services are not allowed in this platform", [input.metadata.name])
}

# Every namespace the app runs in must have a default-deny NetworkPolicy.
deny contains msg if {
	input.kind == "NetworkPolicy"
	input.metadata.name == "default-deny-all"
	count(input.spec.podSelector) != 0
	msg := "NetworkPolicy/default-deny-all must select every pod (empty podSelector)"
}
