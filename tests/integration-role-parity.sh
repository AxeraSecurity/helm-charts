#!/usr/bin/env bash
# The integration identity has the same rights from both charts. A cluster is registered with the platform chart's token or
# with the agent chart's, and the product asks both for the same things.
#
#   tests/integration-role-parity.sh
#
# Needs helm 3. Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
export KUBECONFIG=/dev/null
WORK=$(mktemp -d "${TMPDIR:-/tmp}/integration-role-parity.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
fail=0

helm template x "$ROOT/charts/axera" --namespace axera-central --set expose.frontend.host=axera.example.test > "$WORK/platform.yaml"
helm template x "$ROOT/charts/axera-force" --namespace axera -f "$ROOT/charts/axera-force/ci/vanilla-values.yaml" > "$WORK/agent.yaml"

# One line per rule of a ClusterRole, without comments and spaces.
rules() { # <rendered file> <role>
  awk -v role="$2" '
    function flush(  i, n, line, rule, inside) {
      if (doc ~ /(^|\n)kind: ClusterRole\n/ && index(doc, "\n  name: " role "\n")) {
        n = split(doc, line, "\n")
        for (i = 1; i <= n; i++) {
          if (line[i] ~ /^rules:/) { inside = 1; continue }
          if (!inside || line[i] ~ /^ *#/ || line[i] ~ /^ *$/) continue
          if (line[i] ~ /^[^ ]/) break
          if (line[i] ~ /^  - / && rule != "") { print rule; rule = "" }
          gsub(/ /, "", line[i])
          rule = rule line[i]
        }
        if (rule != "") print rule
      }
      doc = ""
    }
    /^---/ { flush(); next }
    { doc = doc $0 "\n" }
    END { flush() }' "$1" | sort
}

for role in role extended agent-deploy; do
  rules "$WORK/platform.yaml" "axera-integration-$role-axera-central" > "$WORK/platform.$role"
  rules "$WORK/agent.yaml" "axera-integration-$role-axera" > "$WORK/agent.$role"
  count=$(wc -l < "$WORK/platform.$role" | tr -d ' ')
  if [ "$count" = 0 ]; then
    echo "FAIL axera-integration-$role: no rule found in the platform chart"; fail=1
  elif diff "$WORK/platform.$role" "$WORK/agent.$role" > "$WORK/diff"; then
    echo "ok   axera-integration-$role: the same $count rules in both charts"
  else
    echo "FAIL axera-integration-$role differs (< platform chart, > agent chart):"; cat "$WORK/diff"; fail=1
  fi
done
exit "$fail"
