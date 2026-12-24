#!/usr/bin/env bash
set -euo pipefail

TARGETS=(
  "d106d6-prod:patroni-docreviewer"
  "d7abee-prod:patroni-foi"
  "04d1a3-prod:patroni-ffa"
  "d7abee-prod:redis-main"
  "d106d6-test:patroni-docreviewer"
  "d7abee-test:patroni-foi"
  "04d1a3-test:patroni-ffa"
  "d7abee-test:redis-main"
  "d106d6-dev:patroni-docreviewer"
  "d7abee-dev:patroni-foi"
  "d7abee-dev:redis-main"
  "04d1a3-dev:patroni-ffa"
)

# Verify active OpenShift session before making changes
if ! oc whoami &>/dev/null; then
  echo "Error: Not logged into an OpenShift cluster. Run 'oc login' first." >&2
  exit 1
fi

for entry in "${TARGETS[@]}"; do
  namespace="${entry%%:*}"
  statefulset="${entry##*:}"

  echo "Scaling statefulset/${statefulset} in ${namespace} to 0..."
  oc scale "statefulset/${statefulset}" --replicas=0 -n "${namespace}"
done

echo "All target StatefulSets scaled to 0."
