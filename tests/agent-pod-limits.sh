#!/usr/bin/env bash
# Render checks of the axera-force chart on OpenShift: the chart's own SCC allows every volume type the agent pod uses,
# whatever its switches are (an SCC that lacks one refuses the WHOLE pod at admission), the size of the flow agent's
# kernel table (flow.cacheMaxFlows), and how many flows may wait in the agent while Kafka is away.
#
# Needs helm 3 and yq v4 (github.com/mikefarah/yq). Renders only (helm template): no cluster is contacted.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); CHART="$ROOT/charts/axera-force"
for tool in helm yq; do command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }; done
export KUBECONFIG=/dev/null
status=0; err() { echo "FAIL $*" >&2; status=1; }
BASE=(-n axera -f "$CHART/ci/openshift-values.yaml")
KRB=(--set kafka.saslMechanism=Gssapi --set kafka.kerberos.principal=axera-agent@EXAMPLE.COM
  --set kafka.kerberos.keytabSecret=kafka-keytab --set-string "kafka.kerberos.krb5Conf=[libdefaults]")
OPTIONS=(--set flow.podNetnsAttach=true --set flow.enablePktDrops=true --set flow.connectionNames=true
  --set process.aiSignals=true --set process.execExport=true --set capture.podNetns=true)

render() { helm template agent "$CHART" "${BASE[@]}" "$@"; }
used_ever=""
check_volumes() { # <name> <args...>
  local name=$1; shift; local out allowed used t
  out=$(render "$@")
  allowed=$(yq 'select(.kind == "SecurityContextConstraints") | .volumes[]' <<< "$out" | sort -u)
  used=$(yq 'select(.kind == "DaemonSet" and .metadata.name == "axera-agent") | .spec.template.spec.volumes[] | keys | .[] | select(. != "name")' <<< "$out" | sort -u)
  [ -n "$allowed" ] || err "$name: no SCC rendered, the check proves nothing"
  [ -n "$used" ] || err "$name: the agent pod has no volumes, the check proves nothing"
  for t in $used; do
    grep -qx "$t" <<< "$allowed" || err "$name: the agent pod uses a volume of type $t, which its SCC does not allow"
  done
  used_ever="$used_ever $used"
}
check_volumes defaults
check_volumes Kerberos "${KRB[@]}"
check_volumes "every opt-in" "${OPTIONS[@]}"
grep -qw emptyDir <<< "$used_ever" || err "no case uses an emptyDir: the Kerberos case proves nothing"

size() { render "$@" | yq 'select(.kind == "DaemonSet" and .metadata.name == "axera-agent") | .spec.template.spec.containers[] | .env[] | select(.name == "CACHE_MAX_FLOWS") | .value'; }
[ "$(size)" = 50000 ] || err "flow table: default $(size), want 50000"
[ "$(size --set flow.cacheMaxFlows=1000000)" = 1000000 ] || err "flow table: 1000000 is rendered as $(size --set flow.cacheMaxFlows=1000000)"
for bad in 0 999 1000001; do
  if render --set flow.cacheMaxFlows=$bad >/dev/null 2>&1; then err "flow table: $bad is accepted"; fi
done

# Bounded in flows on a node of any size: 500 flows a message, 200 messages in the pipeline's queue, 12 readings before it.
agent_env() { render | yq 'select(.kind == "DaemonSet" and .metadata.name == "axera-agent") | .spec.template.spec.containers[] | .env[] | select(.name == "'"$1"'") | .value'; }
queue=$(render | yq 'select(.kind == "ConfigMap" and .data["flp.yaml"] != null) | .data["flp.yaml"]' | yq '.parameters[] | select(.name == "ingest") | .ingest.grpc.bufferLength')
[ "$(agent_env GRPC_MESSAGE_MAX_FLOWS)" = 500 ] || err "waiting flows: a message holds $(agent_env GRPC_MESSAGE_MAX_FLOWS), want 500"
[ "$(agent_env EXPORTER_BUFFER_LENGTH)" = 12 ] || err "waiting flows: the agent holds $(agent_env EXPORTER_BUFFER_LENGTH) readings, want 12"
[ "$queue" = 200 ] || err "waiting flows: the pipeline's queue holds $queue messages, want 200"
[ $status = 0 ] && echo "agent-pod-limits: ok"
exit $status
