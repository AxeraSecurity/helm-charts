#!/usr/bin/env bash
# A namespace with a ResourceQuota on CPU or memory refuses a pod with a container that names none, so every container
# of the axera chart has a CPU and a memory request, and a memory limit but for the AI model copy. The API starts the
# backup and restore Jobs itself: the chart gives it theirs in BACKUP_JOB_RESOURCES (resources.backup).
#
#   tests/container-resources.sh
#
# Needs helm 3 and yq v4. Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
export KUBECONFIG=/dev/null
fail=0
render() { helm template x "$ROOT/charts/axera" --set expose.frontend.host=axera.example.test "$@"; }

# "workload/container cpu-request memory-request memory-limit" for each container of the manifests on stdin
containers() {
  yq -N 'select(.kind == "Pod" or .spec.template.spec != null)
    | .metadata.name as $w | (.spec.template.spec // .spec)
    | ((.initContainers // []) + (.containers // []))[]
    | $w + "/" + .name + " " + (.resources.requests.cpu // "-") + " " + (.resources.requests.memory // "-") + " " + (.resources.limits.memory // "-")' -
}
backup_env() { yq -N 'select(.kind == "Deployment" and .metadata.name == "api") | .spec.template.spec.containers[].env[] | select(.name == "BACKUP_JOB_RESOURCES") | .value' -; }

all=(--set ai.enabled=true --set mcp.enabled=true --set allowDropMonitor.enabled=true --set kafka.enableUI=true
     --set kafka.remoteAccess.enabled=true --set kafka.remoteAccess.advertisedHost=192.0.2.10 --set 'kafka.remoteAccess.users={cluster-a}')
seen=""
check() { # $1 label, rest: helm args
  local label=$1 list bad; shift
  list=$(render "$@" | containers)
  bad=$(awk '{ limitless = ($1 ~ /\/load-models$/); if ($2 == "-" || $3 == "-" || (($4 == "-") != limitless)) print "     " $0 }' <<< "$list")
  seen+=$'\n'$list
  if [ -n "$list" ] && [ -z "$bad" ]; then echo "ok   $label: $(wc -l <<< "$list" | tr -d ' ') containers"; else echo "FAIL $label:"; echo "$bad"; fail=1; fi
}
for d in openshift k3s rke2 anthos vanilla; do
  dist=(--set "global.distribution=$d"); [ "$d" = anthos ] && dist+=(--set istio.virtualService.gateway=istio-system/axera-gateway)
  check "$d" "${dist[@]}"
  check "$d, everything on" "${dist[@]}" "${all[@]}"
  check "$d, the model from its image" "${dist[@]}" "${all[@]}" --set ai.modelSource=image \
    --set images.aiModelWeights.repo=registry.example.test/models --set images.aiModelWeights.tag=1
done
grep -q '/load-models ' <<< "$seen" || { echo "FAIL no render has load-models: its exception proves nothing"; fail=1; }

backup() { # $1 label, $2 wanted value, rest: helm args
  local label=$1 want=$2 got; shift 2
  got=$(render "$@" | backup_env)
  if [ "$got" = "$want" ]; then echo "ok   backup Jobs, $label: ${want:-nothing given}"; else echo "FAIL backup Jobs, $label: got [$got], want [$want]"; fail=1; fi
}
backup "default" '{"requests":{"cpu":"50m","memory":"128Mi"}}'
backup "a limit set" '{"limits":{"memory":"1Gi"},"requests":{"cpu":"50m","memory":"128Mi"}}' --set resources.backup.limits.memory=1Gi
backup "backups off" "" --set backup.enabled=false
exit "$fail"
