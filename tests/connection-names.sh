#!/usr/bin/env bash
# Render checks of the axera-force chart's flow.connectionNames switch (off by default).
#
#   tests/connection-names.sh                              # every case, on every distribution's ci values
#   tests/connection-names.sh --against axera-force-2.3.0.tgz
#       # also: off, the chart renders exactly what the archive renders, apart from the two fixed image lines
#
# On: the flow agent gets AXERA_CONNECTION_NAMES=true, the pipeline's east-west and external compact stages carry the
# fields, and only the fixed agent and pipeline run (the stock images swap even with DNS tracking off; the fixed
# builds from a mirror are taken by tag or digest; any other image fails the render). Off (unset or false): no env
# var, no rule, the same render as false.
# Needs helm 3 and yq v4 (github.com/mikefarah/yq). Renders only (helm template): no cluster is contacted.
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
[ "$(value .flow.connectionNames)" = false ] || { echo "FAIL: flow.connectionNames is not off by default" >&2; exit 1; }
fail=0
err() { echo "FAIL: $*" >&2; fail=1; }

render() { local ci=$1; shift; helm template t "$CHART" -n axera -f "$ci" "$@" 2>/dev/null; }
images() { # "agent pipeline" as the DaemonSet renders them
  yq -N -r 'select(.kind=="DaemonSet" and .metadata.name=="axera-agent") | .spec.template.spec.containers[]
         | select(.name=="ebpf-agent" or .name=="flowlogs-pipeline") | .name + " " + .image' \
    | sort | awk '{print $2}' | paste -sd' ' -
}
env_value() { # the flow agent's AXERA_CONNECTION_NAMES, or "unset"
  local v
  v=$(yq -N -r 'select(.kind=="DaemonSet" and .metadata.name=="axera-agent") | .spec.template.spec.containers[]
         | select(.name=="ebpf-agent") | .env[] | select(.name=="AXERA_CONNECTION_NAMES") | .value')
  echo "${v:-unset}"
}
rules() { # stage: the inputs of its rules that are connection names
  yq -N -r 'select(.kind=="ConfigMap" and .data["flp.yaml"] != null) | .data["flp.yaml"]' \
    | yq -r ".parameters[] | select(.name==\"$1\") | .transform.generic.rules[].input" 2>/dev/null \
    | grep -xE 'TlsServerName|ConnectHost|HttpAiPath|Ja3|Ja4' | paste -sd' ' - || true
}

DIGEST=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
DIGEST2=sha256:fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210
MIRROR_AGENT=registry.example/mirror/flow-agent:v1.11.3-axera2
MIRROR_FLP=registry.example/mirror/axera-flowlogs-pipeline:v1.11.5-axera2
PINNED_STOCK_AGENT="quay.io/netobserv/netobserv-ebpf-agent@${STOCK_AGENT##*@}"

for ci in "$CHART"/ci/*-values.yaml; do
  name=$(basename "$ci" -values.yaml)

  # Off: unset and false render the same, with no env var and no rule.
  unset_out=$(render "$ci")
  false_out=$(render "$ci" --set flow.connectionNames=false)
  [ "$unset_out" = "$false_out" ] || err "$name: connectionNames=false renders differently from unset"
  [ "$(env_value <<<"$unset_out")" = unset ] || err "$name: off, the agent gets AXERA_CONNECTION_NAMES"
  for stage in compact cluster_out_egress_compact; do
    [ -z "$(rules "$stage" <<<"$unset_out")" ] || err "$name: off, stage $stage carries connection names"
  done

  # On.
  for dns in true false; do
    on=$(render "$ci" --set flow.connectionNames=true --set flow.enableDnsTracking=$dns)
    [ "$(env_value <<<"$on")" = true ] || err "$name (DNS tracking $dns): on, AXERA_CONNECTION_NAMES is $(env_value <<<"$on")"
    [ "$(images <<<"$on")" = "$FIXED_AGENT $FIXED_FLP" ] \
      || err "$name (DNS tracking $dns): on, rendered [$(images <<<"$on")], want the fixed agent and pipeline"
    [ "$(rules compact <<<"$on")" = "TlsServerName ConnectHost HttpAiPath" ] \
      || err "$name (DNS tracking $dns): on, compact carries [$(rules compact <<<"$on")]"
    [ "$(rules cluster_out_egress_compact <<<"$on")" = "TlsServerName ConnectHost HttpAiPath Ja3 Ja4" ] \
      || err "$name (DNS tracking $dns): on, cluster_out_egress_compact carries [$(rules cluster_out_egress_compact <<<"$on")]"
  done

  # On, the fixed builds from a mirror are taken.
  while IFS='|' read -r what want args; do
    [ -n "$what" ] || continue
    # shellcheck disable=SC2086
    got=$(eval render "\"$ci\"" --set flow.connectionNames=true $args | images)
    [ "$got" = "$want" ] || err "$name, $what: rendered [$got], want [$want]"
  done <<EOF
both from a mirror by tag|$MIRROR_AGENT $MIRROR_FLP|--set images.flowAgent=$MIRROR_AGENT --set images.flowPipeline=$MIRROR_FLP
the agent from a mirror, the pipeline at the stock image|$MIRROR_AGENT $FIXED_FLP|--set images.flowAgent=$MIRROR_AGENT
both from a mirror by digest alone|registry.example/m/a@$DIGEST registry.example/m/f@$DIGEST2|--set images.flowAgent=registry.example/m/a@$DIGEST --set flowAgentFix.image=quay.io/axera/flow-agent:v1.11.3-axera2@$DIGEST --set images.flowPipeline=registry.example/m/f@$DIGEST2 --set flowPipelineFix.image=quay.io/axera/axera-flowlogs-pipeline:v1.11.5-axera2@$DIGEST2
EOF

  # On, any other image is refused, and the message names the switch and the image to mirror; off, it renders.
  while IFS='|' read -r what mirror args; do
    [ -n "$what" ] || continue
    # shellcheck disable=SC2086
    if out=$(eval helm template t "\"$CHART\"" -n axera -f "\"$ci\"" --set flow.connectionNames=true $args 2>&1); then
      err "$name, $what: rendered with connection names on"
    elif ! grep -q "flow.connectionNames" <<<"$out" || ! grep -qF "$mirror" <<<"$out"; then
      err "$name, $what: the message does not name the switch and $mirror: $(tail -1 <<<"$out")"
    fi
    # shellcheck disable=SC2086
    eval helm template t "\"$CHART\"" -n axera -f "\"$ci\"" $args >/dev/null 2>&1 || err "$name, $what: off, the render fails"
  done <<EOF
a custom agent|$FIXED_AGENT|--set images.flowAgent=registry.example/mirror/netobserv-ebpf-agent:v1.11.3-community
the stock agent pinned by digest|$FIXED_AGENT|--set images.flowAgent=$PINNED_STOCK_AGENT
a look-alike agent tag|$FIXED_AGENT|--set images.flowAgent=registry.example/mirror/flow-agent:v1.11.3-axera20
a custom pipeline|$FIXED_FLP|--set images.flowPipeline=registry.example/mirror/flowlogs-pipeline:v1.11.5-community
EOF

  if [ -n "$AGAINST" ]; then
    # Off, the render is the published chart's but for the two fixed image lines (DNS tracking on swaps them).
    x=$(sed -e "s#$FIXED_AGENT#$STOCK_AGENT#g" -e "s#$FIXED_FLP#$STOCK_FLP#g" <<<"$unset_out")
    y=$(helm template t "$AGAINST" -n axera -f "$ci" 2>/dev/null)
    [ -n "$x" ] && [ "$x" = "$y" ] || err "$name: off, the render differs from $(basename "$AGAINST") beyond the two image lines"
  fi
done

[ "$fail" = 0 ] && echo "connection-names: every case passed" || exit 1
