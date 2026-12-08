#!/usr/bin/env bash
# Render check of the axera chart's local AI model server: its container carries OLLAMA_NO_CLOUD=1, the server's
# documented switch that stops its calls to its vendor's cloud (model recommendations, cloud tags) at start and every
# few minutes. Checked for every model source. The model-pull Job only talks to the in-namespace server and needs
# nothing. Needs helm 3 and yq v4. Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHART="$ROOT/charts/axera"
for tool in helm yq; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
done
export KUBECONFIG=/dev/null
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail=0
err() { echo "FAIL: $*" >&2; fail=1; }
cases=0
for source in registry image preloaded; do
  extra=()
  [ $source = image ] && extra=(--set images.aiModelWeights.repo=registry.example.com/models/weights --set images.aiModelWeights.tag=1)
  if ! out=$(helm template t "$CHART" -n team-a --set global.distribution=openshift --set ai.enabled=true \
    --set ai.modelSource=$source "${extra[@]}" 2>"$TMP/err"); then
    err "modelSource=$source: render failed: $(cat "$TMP/err")"
    continue
  fi
  servers=$(printf '%s\n' "$out" | yq -N 'select(.spec.template.spec.containers != null) | .spec.template.spec.containers[] | select(.name == "ai-model") | .name' | wc -l | tr -d ' ')
  [ "$servers" = 1 ] || { err "modelSource=$source: $servers model server containers rendered, want 1"; continue; }
  got=$(printf '%s\n' "$out" | yq -N -r 'select(.spec.template.spec.containers != null) | .spec.template.spec.containers[] | select(.name == "ai-model") | .env[] | select(.name == "OLLAMA_NO_CLOUD") | .value')
  [ "$got" = 1 ] || err "modelSource=$source: the model server container's OLLAMA_NO_CLOUD is '$got', want 1"
  cases=$((cases + 1))
done
[ $fail = 0 ] && echo "PASS: $cases renders keep the model server off its vendor's cloud"
exit $fail
