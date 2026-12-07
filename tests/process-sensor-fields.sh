#!/usr/bin/env bash
# Render check of the axera-force chart's sensor export lists (field-filters): on every distribution's ci values, with
# exec export off and on, every INCLUDE line is exactly the contract list Axera's ingest reads (the operator's chart and
# the backend's shipped sensor manifests carry the same strings). Since PR 10b: process.start_time, right after
# process.flags, so a process the agent replays at its own start is judged by its own start.
# Needs helm 3 and yq v4 (github.com/mikefarah/yq). Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHART="$ROOT/charts/axera-force"
for tool in helm yq; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
done
export KUBECONFIG=/dev/null

PROCESS="process.binary,process.arguments,process.pid,process.uid,process.exec_id,process.docker,process.in_init_tree,process.flags,process.start_time,process.pod.namespace,process.pod.name,process.pod.workload,process.pod.workload_kind,process.pod.container.name,process.pod.container.image,process.pod.container.pid,process.pod.container.start_time,process.pod.container.maybe_exec_probe"
PARENT="parent.pid,parent.exec_id,parent.binary,parent.docker,parent.pod.namespace,parent.pod.name,parent.pod.workload,parent.pod.workload_kind,parent.pod.container.name,parent.pod.container.image"
KPROBE='{"event_set":["PROCESS_KPROBE"],"fields":"'"$PROCESS,$PARENT"',function_name,args,policy_name,action","action":"INCLUDE"}'
EXEC='{"event_set":["PROCESS_EXEC"],"fields":"'"$PROCESS,$PARENT"'","action":"INCLUDE"}'

fail=0
err() { echo "FAIL: $*" >&2; fail=1; }
filters() { # the field-filters lines as rendered
  helm template t "$CHART" -n axera "$@" 2>/dev/null \
    | yq -N -r 'select(.kind=="ConfigMap" and .data["field-filters"] != null) | .data["field-filters"]' | sed '/^$/d'
}

cases=0
for ci in "$CHART"/ci/*.yaml; do
  for exec in false true; do
    got=$(filters -f "$ci" --set process.execExport=$exec)
    want=$KPROBE
    [ $exec = true ] && want=$(printf '%s\n%s' "$KPROBE" "$EXEC")
    [ "$got" = "$want" ] || err "$(basename "$ci"), execExport=$exec: field-filters are not the contract lists:
$got"
    cases=$((cases + 1))
  done
done
[ $fail = 0 ] && echo "PASS: $cases renders carry exactly the contract lists (process.start_time included)"
exit $fail
