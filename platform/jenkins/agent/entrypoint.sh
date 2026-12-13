#!/usr/bin/env bash
# Waits for the controller, reads this node's inbound secret through the API
# (as the admin defined by JCasC), then starts the WebSocket agent.
set -euo pipefail

: "${JENKINS_URL:?}" "${JENKINS_AGENT_NAME:?}"
admin_password="$(cat /run/secrets/jenkins_admin_password)"

echo "waiting for ${JENKINS_URL} ..."
until curl -fsS -o /dev/null -u "admin:${admin_password}" "${JENKINS_URL}/computer/${JENKINS_AGENT_NAME}/api/json"; do
  sleep 3
done

secret="$(curl -fsS -u "admin:${admin_password}" \
  "${JENKINS_URL}/computer/${JENKINS_AGENT_NAME}/jenkins-agent.jnlp" |
  sed -n 's:.*<argument>\([a-f0-9]\{64\}\)</argument>.*:\1:p' | head -n1)"
unset admin_password

# jenkins-agent reads its settings from these variables.
export JENKINS_SECRET="${secret}" JENKINS_WEB_SOCKET=true JENKINS_AGENT_WORKDIR=/home/jenkins/agent
exec /usr/local/bin/jenkins-agent
