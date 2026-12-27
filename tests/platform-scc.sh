#!/usr/bin/env bash
# Render checks of the axera chart's SCC on OpenShift: no privilege escalation, every capability dropped, and only with
# the in-cluster AI model server the four file capabilities that server asks for; no container asks for more than that.
#
# Needs helm 3, yq v4 (github.com/mikefarah/yq) and python3. Renders only (helm template): no cluster is contacted.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); CHART="$ROOT/charts/axera"
for tool in helm yq python3; do command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }; done
export KUBECONFIG=/dev/null
T=$(mktemp -d "${TMPDIR:-/tmp}/axera-scc.XXXXXX"); trap 'rm -rf "$T"' EXIT

render() { # <name> <args...>
  local name=$1; shift
  helm template axera "$CHART" --namespace axera-central --set expose.frontend.host=axera.example.test --set mcp.enabled=true \
    --set allowDropMonitor.enabled=true --set kafka.enableUI=true "$@" \
    | yq -N -o=json -I=0 'select(.kind == "SecurityContextConstraints" or .kind == "Deployment" or .kind == "StatefulSet" or .kind == "Job")' > "$T/$name"
}
OCP=(--api-versions security.openshift.io/v1 --api-versions config.openshift.io/v1 --api-versions route.openshift.io/v1)
SERVER=(--set ai.enabled=true --set ai.modelSource=image --set images.aiModelWeights.repo=models --set images.aiModelWeights.tag=v1)
render ocp-off "${OCP[@]}"
render ocp-server "${OCP[@]}" "${SERVER[@]}"
render ocp-endpoint "${OCP[@]}" --set ai.enabled=true --set ai.external=true --set ai.baseUrl=http://models.ai.svc:11434
render ocp-noscc "${OCP[@]}" "${SERVER[@]}" --set global.createSCC=false
render k3s "${SERVER[@]}" --set global.distribution=k3s

python3 -I - "$T" <<'PY'
import json, os, sys

FOUR = ["CHOWN", "DAC_OVERRIDE", "FOWNER", "FSETID"]
# case: the capabilities the SCC allows; None: no SCC is rendered
CASES = {"ocp-off": [], "ocp-server": FOUR, "ocp-endpoint": [], "ocp-noscc": None, "k3s": None}
failed = 0

def check(what, got, want):
    global failed
    if got != want:
        failed = 1
        print(f"FAIL {what}: {json.dumps(got)}, want {json.dumps(want)}", file=sys.stderr)

for case, allowed in CASES.items():
    objects = [json.loads(line) for line in open(os.path.join(sys.argv[1], case)) if line.strip()]
    sccs = [o for o in objects if o["kind"] == "SecurityContextConstraints"]
    check(f"{case}: SCCs", [s["metadata"]["name"] for s in sccs], [] if allowed is None else ["axera-scc-axera-central"])
    for scc in sccs:
        check(f"{case}: what the SCC never allows",
              [k for k in ("allowPrivilegedContainer", "allowPrivilegeEscalation", "defaultAllowPrivilegeEscalation", "allowHostDirVolumePlugin",
                           "allowHostNetwork", "allowHostPID", "allowHostIPC", "allowHostPorts") if scc.get(k) is not False], [])
        check(f"{case}: capabilities", [scc["requiredDropCapabilities"], scc["allowedCapabilities"], scc["defaultAddCapabilities"]], [["ALL"], allowed, []])
    containers = [(o["metadata"]["name"], c) for o in objects if o["kind"] != "SecurityContextConstraints"
                  for c in o["spec"]["template"]["spec"].get("initContainers", []) + o["spec"]["template"]["spec"]["containers"]]
    if len(containers) < 12:
        check(f"{case}: containers rendered (too few prove nothing)", len(containers), ">= 12")
    asks = [[w, c["name"], c["securityContext"]["capabilities"]] for w, c in containers if c.get("securityContext", {}).get("capabilities", {}).get("add")]
    wants = {"drop": ["ALL"], "add": FOUR}
    check(f"{case}: who asks for a capability", asks, [["ollama", "load-models", wants], ["ollama", "ai-model", wants]] if allowed == FOUR else [])
    check(f"{case}: privileged or escalating containers",
          [[w, c["name"]] for w, c in containers if c.get("securityContext", {}).get("privileged") or c.get("securityContext", {}).get("allowPrivilegeEscalation")], [])
    server = [c["securityContext"].get("readOnlyRootFilesystem") for w, c in containers if w == "ollama"]
    check(f"{case}: the model server's read-only roots", server, [True, True] if case in ("ocp-server", "ocp-noscc", "k3s") else [])
if not failed:
    print("platform-scc: ok")
sys.exit(failed)
PY
