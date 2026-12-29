#!/usr/bin/env bash
# Render checks of the audit forwarder's rights in the axera-force chart: it reads one host directory as root, without
# a privileged container, a host namespace or a Kubernetes token, and on OpenShift without a capability; there it has an
# SCC of its own, and the built-in privileged one only with createSCC false. Also: it keeps its events while the API is away.
#
# Needs helm 3, yq v4 (github.com/mikefarah/yq) and python3. Renders only (helm template): no cluster is contacted.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd); CHART="$ROOT/charts/axera-force"
for tool in helm yq python3; do command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }; done
export KUBECONFIG=/dev/null
T=$(mktemp -d "${TMPDIR:-/tmp}/axera-forwarder.XXXXXX"); trap 'rm -rf "$T"' EXIT

render() { # <name> <ci values> <args...>
  local name=$1 ci=$2; shift 2
  helm template agent "$CHART" -n axera -f "$CHART/ci/$ci-values.yaml" --set auditForwarder.enabled=true "$@" \
    | yq -N -o=json -I=0 'select(. != null)' > "$T/$name"
}
IN=(--set auditForwarder.internalToken=t --set auditForwarder.targetUri=http://api.axera-central.svc:8080/api/Internal/Audit)
OUT=(--set auditForwarder.ingestToken.secretName=axera-audit-ingest-token --set auditForwarder.caCert=PEM
  --set auditForwarder.targetUri=https://axera.example.com/api/ingest/audit)
LOG=(--set auditForwarder.logDir=/var/log/audit)
render ocp-in openshift "${IN[@]}"
render ocp-out openshift "${OUT[@]}"
render ocp-noscc openshift "${IN[@]}" --set createSCC=false
for ci in k3s rke2 vanilla; do render "$ci" "$ci" "${IN[@]}" "${LOG[@]}"; done
render vanilla-scc vanilla "${IN[@]}" "${LOG[@]}" --set createSCC=true

# An upgrade that gives the forwarder its own SCC names the check that its earlier binding is gone: Helm reports success
# even when it could not remove it. helm template skips NOTES.txt, so a copy of the chart renders it as a ConfigMap's text.
cp -R "$CHART" "$T/notes"
{ printf '{{- define "notesCheck.body" -}}\n'; cat "$CHART/templates/NOTES.txt"; printf '\n{{- end -}}\n'; } > "$T/notes/templates/_notes-check.tpl"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: { name: notes-check }\ndata:\n  notes: |\n{{ include "notesCheck.body" . | indent 4 }}\n' \
  > "$T/notes/templates/notes-check.yaml"
asks() { # <how often the notes name the check> <ci values> <args...>
  local want=$1 ci=$2 got; shift 2
  helm template agent "$T/notes" -n axera -f "$CHART/ci/$ci-values.yaml" --set auditForwarder.enabled=true "${IN[@]}" \
    --show-only templates/notes-check.yaml "$@" > "$T/n"
  got=$(grep -c 'kubectl get clusterrolebinding axera-audit-forwarder-scc' "$T/n" || true)
  [ "$got" = "$want" ] || { echo "FAIL notes $ci $*: the check of the earlier binding $got times, want $want" >&2; exit 1; }
}
asks 1 openshift --is-upgrade
asks 0 openshift
asks 0 openshift --is-upgrade --set createSCC=false
asks 0 vanilla --is-upgrade "${LOG[@]}"

python3 -I - "$T" <<'PY'
import json, os, re, sys

NAME, SCC, USE, PRIVILEGED = "axera-audit-forwarder", "axera-audit-forwarder-axera", "axera-audit-forwarder-use-scc", "axera-audit-forwarder-scc"
READ = ["DAC_OVERRIDE"]
# case: the capabilities the container adds, and whether an SCC of its own is rendered
CASES = {"ocp-in": ([], True), "ocp-out": ([], True), "ocp-noscc": ([], False), "k3s": (READ, False), "rke2": (READ, False),
         "vanilla": (READ, False), "vanilla-scc": (READ, True)}
failed = 0

def check(what, got, want):
    global failed
    if got != want:
        failed = 1
        print(f"FAIL {what}: {json.dumps(got)}, want {json.dumps(want)}", file=sys.stderr)

for case, (added, own_scc) in CASES.items():
    objects = [json.loads(line) for line in open(os.path.join(sys.argv[1], case)) if line.strip()]
    one = lambda kind, name: next((o for o in objects if o["kind"] == kind and o["metadata"]["name"] == name), None)
    pod = one("DaemonSet", NAME)["spec"]["template"]["spec"]
    container, volumes = pod["containers"][0], {v["name"]: next(k for k in v if k != "name") for v in pod["volumes"]}
    capabilities = {"drop": ["ALL"], **({"add": added} if added else {})}
    check(f"{case}: the container", container["securityContext"],
          {"privileged": False, "runAsUser": 0, "allowPrivilegeEscalation": False, "readOnlyRootFilesystem": True,
           "capabilities": capabilities, "seccompProfile": {"type": "RuntimeDefault"}, "seLinuxOptions": {"type": "spc_t"}})
    check(f"{case}: containers", len(pod["containers"]) + len(pod.get("initContainers", [])), 1)
    check(f"{case}: a token in the pod", pod.get("automountServiceAccountToken"), False)
    check(f"{case}: host namespaces", [k for k in ("hostNetwork", "hostPID", "hostIPC") if pod.get(k)], [])
    # A restart of the API takes a minute or two: with five tries (12 s) its audit events were lost.
    check(f"{case}: tries while the API is away", re.findall(r"^ +(retry_\w+: \d+)$", one("ConfigMap", f"{NAME}-config")["data"]["vector.yaml"], re.M),
          ["retry_attempts: 500", "retry_max_duration_secs: 30"])
    host = [m for m in container["volumeMounts"] if volumes[m["name"]] == "hostPath"]
    check(f"{case}: host mounts, all read-only", [m.get("readOnly") for m in host], [True])

    scc, bound = one("SecurityContextConstraints", SCC), one("ClusterRoleBinding", PRIVILEGED)
    check(f"{case}: an SCC of its own", scc is not None, own_scc)
    check(f"{case}: the built-in privileged SCC", bound and bound["roleRef"]["name"],
          "system:openshift:scc:privileged" if case == "ocp-noscc" else None)
    if scc is None:
        check(f"{case}: a Role without an SCC", one("Role", USE), None)
        continue
    allowed = {k: v for k, v in scc.items() if k not in ("apiVersion", "kind", "metadata", "volumes")}
    anyone = {"type": "RunAsAny"}
    check(f"{case}: the SCC", allowed,
          {**{k: False for k in ("allowPrivilegedContainer", "allowPrivilegeEscalation", "defaultAllowPrivilegeEscalation", "allowHostNetwork",
                                 "allowHostPID", "allowHostIPC", "allowHostPorts")},
           "allowHostDirVolumePlugin": True, "readOnlyRootFilesystem": True, "requiredDropCapabilities": ["ALL"],
           "allowedCapabilities": added, "defaultAddCapabilities": [], "seccompProfiles": ["runtime/default"],
           "seLinuxContext": anyone, "runAsUser": anyone, "fsGroup": anyone, "supplementalGroups": anyone,
           "users": [f"system:serviceaccount:axera:{NAME}"]})
    # An SCC that lacks one volume type refuses the whole pod; the CA's Secret is a volume only where a CA is set.
    check(f"{case}: volume types the SCC lacks", sorted(set(volumes.values()) - set(scc["volumes"])), [])
    check(f"{case}: volume types", scc["volumes"], ["configMap", "emptyDir", "hostPath", "secret"])
    check(f"{case}: the Role", one("Role", USE)["rules"],
          [{"apiGroups": ["security.openshift.io"], "resources": ["securitycontextconstraints"], "resourceNames": [SCC], "verbs": ["use"]}])
    binding = one("RoleBinding", USE)
    check(f"{case}: its binding", [binding["roleRef"]["kind"], binding["roleRef"]["name"], binding["subjects"]],
          ["Role", USE, [{"kind": "ServiceAccount", "name": NAME, "namespace": "axera"}]])
if not failed:
    print("audit-forwarder-rights: ok")
sys.exit(failed)
PY
