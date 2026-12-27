#!/usr/bin/env bash
# Render checks of where the axera-force chart lets its pods run (the agent DaemonSet and the GPU reader): Linux amd64
# nodes, and never a node that runs no DaemonSet pod (AWS Fargate, virtual-kubelet), whatever affinity is set.
#
# Needs helm 3, yq v4 (github.com/mikefarah/yq) and python3. Renders only (helm template): no cluster is contacted.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); CHART="$ROOT/charts/axera-force"
for tool in helm yq python3; do command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }; done
export KUBECONFIG=/dev/null
T=$(mktemp -d "${TMPDIR:-/tmp}/axera-placement.XXXXXX"); trap 'rm -rf "$T"' EXIT

render() { # <name> <args...>
  local name=$1; shift
  helm template agent "$CHART" -n axera -f "$CHART/ci/vanilla-values.yaml" --set gpu.enabled=true --set gpu.namespace=gpu-operator \
    --set images.gpuReader=registry.example.com/axera-gpu-reader:1 "$@" \
    | yq -N -o=json -I=0 'select(.kind == "DaemonSet" or .kind == "Deployment")' > "$T/$name"
}
OWN='{"nodeAffinity":{"preferredDuringSchedulingIgnoredDuringExecution":[{"weight":1,"preference":{"matchExpressions":[{"key":"disk","operator":"Exists"}]}}],
  "requiredDuringSchedulingIgnoredDuringExecution":{"nodeSelectorTerms":[{"matchExpressions":[{"key":"pool","operator":"In","values":["a"]}]},
  {"matchFields":[{"key":"metadata.name","operator":"In","values":["n1"]}]},{}]}},"podAntiAffinity":{"preferredDuringSchedulingIgnoredDuringExecution":[]}}'
render defaults
render own --set-json "affinity=$OWN"
render preference --set-json 'affinity={"nodeAffinity":{"preferredDuringSchedulingIgnoredDuringExecution":[]}}'
render empty --set-json 'affinity={"nodeAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":{"nodeSelectorTerms":[]}}}'
render selector --set-json 'nodeSelector={"kubernetes.io/arch":"arm64","pool":"infra"}'

# The install notes go by the architecture that is asked for in the end. helm template skips NOTES.txt, so a copy of the
# chart renders it as a ConfigMap's text.
cp -R "$CHART" "$T/notes"
{ printf '{{- define "notesCheck.body" -}}\n'; cat "$CHART/templates/NOTES.txt"; printf '\n{{- end -}}\n'; } > "$T/notes/templates/_notes-check.tpl"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: { name: notes-check }\ndata:\n  notes: |\n{{ include "notesCheck.body" . | indent 4 }}\n' \
  > "$T/notes/templates/notes-check.yaml"
notes() { # <the arch sentence it must hold, empty = none> <args...>
  local want=$1; shift
  helm template agent "$T/notes" -n axera -f "$CHART/ci/vanilla-values.yaml" --show-only templates/notes-check.yaml "$@" > "$T/n"
  got=$(grep -oE 'runs on amd64 nodes only|WARNING: nodeSelector picks [a-z0-9]+ nodes' "$T/n" || true)
  [ "$got" = "$want" ] || { echo "FAIL notes $*: '$got', want '$want'" >&2; exit 1; }
}
notes 'runs on amd64 nodes only'
notes '' --set requireAmd64=false
notes 'runs on amd64 nodes only' --set requireAmd64=false --set-json 'nodeSelector={"kubernetes.io/arch":"amd64"}'
notes 'WARNING: nodeSelector picks arm64 nodes' --set-json 'nodeSelector={"kubernetes.io/arch":"arm64"}'

OWN=$OWN python3 -I - "$T" <<'PY'
import json, os, sys

REQUIRED = "requiredDuringSchedulingIgnoredDuringExecution"
NEVER = [{"key": "eks.amazonaws.com/compute-type", "operator": "NotIn", "values": ["fargate"]},
         {"key": "type", "operator": "NotIn", "values": ["virtual-kubelet"]}]
ALONE = {REQUIRED: {"nodeSelectorTerms": [{"matchExpressions": NEVER}]}}
own = json.loads(os.environ["OWN"])
# Terms are alternatives, so each one that selects a node gets the rule; an empty one selects none and stays empty.
terms = own["nodeAffinity"][REQUIRED]["nodeSelectorTerms"]
terms[0]["matchExpressions"] = terms[0]["matchExpressions"] + NEVER
terms[1]["matchExpressions"] = NEVER
amd64 = {"kubernetes.io/arch": "amd64", "kubernetes.io/os": "linux"}
CASES = {
    "defaults": ({"nodeAffinity": ALONE}, amd64),
    "own": (own, amd64),
    "empty": ({"nodeAffinity": {REQUIRED: {"nodeSelectorTerms": []}}}, amd64),  # refused by Kubernetes, not widened
    "preference": ({"nodeAffinity": {"preferredDuringSchedulingIgnoredDuringExecution": [], **ALONE}}, amd64),
    "selector": ({"nodeAffinity": ALONE}, {"kubernetes.io/arch": "arm64", "kubernetes.io/os": "linux", "pool": "infra"}),
}
failed = 0
for case, want in CASES.items():
    objects = [json.loads(line) for line in open(os.path.join(sys.argv[1], case)) if line.strip()]
    pods = {o["metadata"]["name"]: o["spec"]["template"]["spec"] for o in objects}
    for name in ("axera-agent", "axera-gpu-reader"):
        got = (pods[name].get("affinity"), pods[name].get("nodeSelector"))
        if got != want:
            failed = 1
            print(f"FAIL {case}: {name}: {json.dumps(got)}, want {json.dumps(want)}", file=sys.stderr)
if not failed:
    print("agent-placement: ok")
sys.exit(failed)
PY
