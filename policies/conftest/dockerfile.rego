# Dockerfile rules (conftest test --parser dockerfile app/Dockerfile).
package dockerfile

import rego.v1

# conftest passes a Dockerfile as a flat list of instructions.
cmds := input

from_images := [lower(c.Value[0]) | some c in cmds; c.Cmd == "from"]

user_values := [c.Value[0] | some c in cmds; c.Cmd == "user"]

deny contains msg if {
	some img in from_images
	endswith(img, ":latest")
	msg := sprintf("base image %q uses the mutable :latest tag", [img])
}

deny contains msg if {
	some cmd in cmds
	cmd.Cmd == "add"
	some v in cmd.Value
	regex.match(`^https?://`, v)
	msg := "ADD with a remote URL is not allowed; download and verify in a RUN step instead"
}

deny contains msg if {
	count(user_values) == 0
	msg := "the image must switch to a non-root USER"
}

deny contains msg if {
	last := user_values[count(user_values) - 1]
	last in {"root", "0", "0:0", "root:root"}
	msg := "the final USER must not be root"
}

deny contains msg if {
	some cmd in cmds
	cmd.Cmd == "run"
	some v in cmd.Value
	regex.match(`(curl|wget)[^|]*\|\s*(ba)?sh`, v)
	msg := "piping a download straight into a shell is not allowed"
}

deny contains msg if {
	some cmd in cmds
	cmd.Cmd == "env"
	some v in cmd.Value
	regex.match(`(?i)(password|secret|token|api_?key)`, v)
	msg := sprintf("possible secret baked into the image via ENV: %q", [v])
}
