#!/usr/bin/env bash
# Render checks of the axera-force chart's whole-DNS-name images: the flow agent swap (flowAgentFix) and the flow
# pipeline that follows the agent (flowPipelineFix).
#
#   tests/flow-agent-fix.sh                              # every case, on every distribution's ci values
#   tests/flow-agent-fix.sh --against axera-force-2.3.0.tgz
#       # also: with DNS tracking off, the chart renders exactly what the archive renders
#
# Needs helm 3 and yq v4 (github.com/mikefarah/yq). Renders only (helm template): no cluster is contacted.
# The fix images are pinned by tag and digest. Until they are pushed the chart carries a placeholder digest, and
# this script fails on it unless ALLOW_DIGEST_PLACEHOLDER=1.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHART="$ROOT/charts/axera-force"
AGAINST=""
if [ "${1:-}" = "--against" ]; then
  [ -n "${2:-}" ] || { echo "usage: $0 [--against <published chart archive>]" >&2; exit 2; }
  AGAINST=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
  [ -f "$AGAINST" ] || { echo "no such archive: $2" >&2; exit 2; }
fi
for tool in helm yq; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
done
export KUBECONFIG=/dev/null

value() { yq -r "$1" "$CHART/values.yaml"; }
STOCK_AGENT=$(value .images.flowAgent)
STOCK_FLP=$(value .images.flowPipeline)
FIXED_AGENT=$(value .flowAgentFix.image)
FIXED_FLP=$(value .flowPipelineFix.image)
fail=0
err() { echo "FAIL: $*" >&2; fail=1; }

[ "$(value .flowAgentFix.replaces)" = "$STOCK_AGENT" ] \
  || err "flowAgentFix.replaces is not images.flowAgent: port the agent patch to the new release, or remove flowAgentFix"
[ "$(value .flowPipelineFix.replaces)" = "$STOCK_FLP" ] \
  || err "flowPipelineFix.replaces is not images.flowPipeline: rebuild the pipeline on the new release, or remove flowPipelineFix"
for img in "$FIXED_AGENT" "$FIXED_FLP"; do
  if [[ "$img" != *@sha256:* ]] || [[ ! "${img##*@}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    if [ "${ALLOW_DIGEST_PLACEHOLDER:-}" = 1 ]; then
      echo "note: $img is not pinned by a real digest yet (allowed by ALLOW_DIGEST_PLACEHOLDER=1)"
    else
      err "$img is not pinned by a real digest: pin the pushed digest, or set ALLOW_DIGEST_PLACEHOLDER=1 before the push"
    fi
  fi
done
grep -qF "image: ${FIXED_AGENT}" "$CHART/Chart.yaml" || err "Chart.yaml's artifacthub.io/images does not list $FIXED_AGENT"
grep -qF "image: ${FIXED_FLP}" "$CHART/Chart.yaml" || err "Chart.yaml's artifacthub.io/images does not list $FIXED_FLP"

# images <ci values> <helm args...>: "agent flp" as the DaemonSet renders them
images() {
  local ci=$1; shift
  helm template t "$CHART" -n axera -f "$ci" "$@" 2>/dev/null \
    | yq -r 'select(.kind=="DaemonSet" and .metadata.name=="axera-agent") | .spec.template.spec.containers[]
             | select(.name=="ebpf-agent" or .name=="flowlogs-pipeline") | .name + " " + .image' \
    | sort | awk '{print $2}' | paste -sd' ' -
}

DIGEST=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
MIRROR_AGENT=registry.example/mirror/flow-agent:v1.11.3-axera2
CUSTOM_AGENT=registry.example/mirror/netobserv-ebpf-agent:v1.11.3-community
CUSTOM_FLP=registry.example/mirror/flowlogs-pipeline:v1.11.5-community
PINNED_STOCK_AGENT="quay.io/netobserv/netobserv-ebpf-agent@${STOCK_AGENT##*@}"

for ci in "$CHART"/ci/*-values.yaml; do
  name=$(basename "$ci" -values.yaml)
  # case | expected agent | expected pipeline | helm args
  while IFS='|' read -r what want_agent want_flp args; do
    [ -n "$what" ] || continue
    # shellcheck disable=SC2086
    got=$(eval images "\"$ci\"" $args) || got=""
    [ "$got" = "$want_agent $want_flp" ] || err "$name, $what: rendered [$got], want [$want_agent $want_flp]"
  done <<EOF
the defaults (DNS tracking on): both fixed|$FIXED_AGENT|$FIXED_FLP|
DNS tracking off: both stock|$STOCK_AGENT|$STOCK_FLP|--set flow.enableDnsTracking=false
the stock agent pinned by digest alone: it sends cut names, the pipeline is kept|$PINNED_STOCK_AGENT|$STOCK_FLP|--set images.flowAgent=$PINNED_STOCK_AGENT
a custom agent: the pipeline is kept|$CUSTOM_AGENT|$STOCK_FLP|--set images.flowAgent=$CUSTOM_AGENT
the fixed agent from a mirror by tag: the pipeline is fixed|$MIRROR_AGENT|$FIXED_FLP|--set images.flowAgent=$MIRROR_AGENT
the fixed agent from a mirror by tag and digest: the pipeline is fixed|$MIRROR_AGENT@$DIGEST|$FIXED_FLP|--set images.flowAgent=$MIRROR_AGENT@$DIGEST
the fixed agent from a mirror by digest alone: the pipeline is fixed|registry.example/mirror/agent@$DIGEST|$FIXED_FLP|--set images.flowAgent=registry.example/mirror/agent@$DIGEST --set flowAgentFix.image=quay.io/axera/flow-agent:v1.11.3-axera2@$DIGEST
the fixed agent from a mirror, DNS tracking off: the pipeline follows the agent|$MIRROR_AGENT|$FIXED_FLP|--set images.flowAgent=$MIRROR_AGENT --set flow.enableDnsTracking=false
a custom pipeline beside the fixed agent: kept|$FIXED_AGENT|$CUSTOM_FLP|--set images.flowPipeline=$CUSTOM_FLP
a look-alike tag is not the fixed agent|registry.example/mirror/flow-agent:v1.11.3-axera20|$STOCK_FLP|--set images.flowAgent=registry.example/mirror/flow-agent:v1.11.3-axera20
a look-alike repository is not the fixed agent|registry.example/mirror/my-flow-agent:v1.11.3-axera2|$STOCK_FLP|--set images.flowAgent=registry.example/mirror/my-flow-agent:v1.11.3-axera2
EOF

  # The pipeline's config judges images.flowPipeline, not the rendered image: the defaults render the same
  # ConfigMap as with the agent pinned (no swap).
  a=$(helm template t "$CHART" -n axera -f "$ci" 2>/dev/null | yq 'select(.kind=="ConfigMap" and (.metadata.name | test("flow-pipeline|flp")))')
  b=$(helm template t "$CHART" -n axera -f "$ci" --set "images.flowAgent=$PINNED_STOCK_AGENT" 2>/dev/null \
      | yq 'select(.kind=="ConfigMap" and (.metadata.name | test("flow-pipeline|flp")))')
  [ -n "$a" ] && [ "$a" = "$b" ] || err "$name: the flow pipeline's ConfigMap changes with the image swap"

  if [ -n "$AGAINST" ]; then
    # With DNS tracking off the swap never happens: the render is the published chart's.
    x=$(helm template t "$CHART" -n axera -f "$ci" --set flow.enableDnsTracking=false 2>/dev/null)
    y=$(helm template t "$AGAINST" -n axera -f "$ci" --set flow.enableDnsTracking=false 2>/dev/null)
    [ -n "$x" ] && [ "$x" = "$y" ] || err "$name: with DNS tracking off the render differs from $(basename "$AGAINST")"
  fi
done

[ "$fail" = 0 ] && echo "flow-agent-fix: every case passed" || exit 1
