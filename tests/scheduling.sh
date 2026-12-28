#!/usr/bin/env bash
# Checks of the axera-force chart's agent placement and of the distribution detection behind the cloud profiles.
#
#   tests/scheduling.sh                                  # every case below
#   tests/scheduling.sh --against axera-force-2.6.0.tgz
#       # also: every distribution's ci values render what the archive renders, the agent's affinity aside
#
# Needs helm 3 (3.13+ for --dry-run=server), yq v4 (github.com/mikefarah/yq) and python3. No real cluster is
# contacted: the detection cases run helm install --dry-run=server against tests/fake-apiserver.py, which serves
# what a fixture in tests/fixtures/scheduling says the cluster holds.
#
# Placement (offline renders of every ci values file and every profile):
#   - the agent DaemonSet selects kubernetes.io/os: linux and, with requireAmd64, kubernetes.io/arch: amd64;
#   - every required node term excludes Fargate and virtual-kubelet nodes, a user term included, and the
#     user's own expressions stay.
# Detection (helm install --dry-run=server):
#   - GKE (Compute Engine nodes) is gke, with tcx under Dataplane V2 and any without it; GKE on bare metal is
#     still anthos; EKS, AKS and k3s keep their distribution, and so do RKE2 and kubeadm on Compute Engine;
#   - the TC guard refuses any where the VPC CNI network policy agent is on, or Cilium runs, and allows tcx.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHART="$ROOT/charts/axera-force"
FIXTURES="$ROOT/tests/fixtures/scheduling"
AGAINST=""
if [ "${1:-}" = "--against" ]; then
  [ -n "${2:-}" ] || { echo "usage: $0 [--against <published chart archive>]" >&2; exit 2; }
  AGAINST=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
  [ -f "$AGAINST" ] || { echo "no such archive: $2" >&2; exit 2; }
fi
for tool in helm yq python3; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
done
export KUBECONFIG=/dev/null

TMP=$(mktemp -d)
SERVER_PID=""
cleanup() { [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT

FAILED=0
fail() { echo "FAIL: $*" >&2; FAILED=1; }
pass() { echo "ok: $*"; }

FILL=(--set clusterName=ci --set kafka.bootstrapServers=kafka.example.com:9093 --set podCIDR=10.4.0.0/14)
render() { helm template axera-force "$CHART" -n axera "$@"; }
agent() { yq -o=json 'select(.kind == "DaemonSet" and .metadata.name == "axera-agent") | .spec.template.spec'; }

# ---- Placement ---------------------------------------------------------------------------------------------
check_placement() { # <label> <helm args...>
  local label=$1; shift
  local spec
  spec=$(render "$@" | agent) || { fail "$label: does not render"; return; }
  python3 - "$label" "$spec" <<'PY' || FAILED=1
import json, sys
label, spec = sys.argv[1], json.loads(sys.argv[2])
sel = spec.get("nodeSelector") or {}
ok = True
if sel.get("kubernetes.io/os") != "linux":
    print(f"FAIL: {label}: nodeSelector lacks kubernetes.io/os: linux"); ok = False
if sel.get("kubernetes.io/arch") != "amd64":
    print(f"FAIL: {label}: nodeSelector lacks kubernetes.io/arch: amd64"); ok = False
terms = (((spec.get("affinity") or {}).get("nodeAffinity") or {})
         .get("requiredDuringSchedulingIgnoredDuringExecution") or {}).get("nodeSelectorTerms") or []
if not terms:
    print(f"FAIL: {label}: no required node affinity"); ok = False
def excludes(term, key, value):
    return any(e.get("key") == key and e.get("operator") == "NotIn" and value in (e.get("values") or [])
               for e in term.get("matchExpressions") or [])
for t in terms:
    if not excludes(t, "eks.amazonaws.com/compute-type", "fargate") or not excludes(t, "type", "virtual-kubelet"):
        print(f"FAIL: {label}: a node term admits Fargate or virtual-kubelet nodes: {t}"); ok = False
print(f"ok: {label}: placed on linux amd64 nodes, off Fargate and virtual-kubelet") if ok else sys.exit(1)
PY
}

for ci in "$CHART"/ci/*-values.yaml; do
  check_placement "ci $(basename "$ci")" -f "$ci"
done
for profile in "$CHART"/profiles/values-*.yaml; do
  check_placement "profile $(basename "$profile")" -f "$profile" "${FILL[@]}"
done

# A user's own term keeps its expressions and gains the exclusion; a second term gets it too.
user=$(render -f "$CHART/ci/vanilla-values.yaml" \
  --set 'affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].key=pool' \
  --set 'affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].operator=Exists' \
  --set 'affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[1].matchExpressions[0].key=zone' \
  --set 'affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[1].matchExpressions[0].operator=Exists' \
  --set 'affinity.podAntiAffinity.preferredDuringSchedulingIgnoredDuringExecution=null' | agent)
keys=$(echo "$user" | yq -p=json -r '[.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[].matchExpressions[].key] | join(",")')
if [ "$keys" = "pool,eks.amazonaws.com/compute-type,type,zone,eks.amazonaws.com/compute-type,type" ]; then
  pass "a user's node terms keep their expressions and each gains the exclusion"
else
  fail "a user's node terms rendered as: $keys"
fi
arch=$(render -f "$CHART/ci/vanilla-values.yaml" --set requireAmd64=false | agent | yq -p=json -r '.nodeSelector["kubernetes.io/arch"] // "none"')
[ "$arch" = "none" ] && pass "requireAmd64: false drops only the arch selection" || fail "requireAmd64: false still selects arch $arch"

# ---- Detection ---------------------------------------------------------------------------------------------
render -f "$CHART/ci/vanilla-values.yaml" --include-crds | yq -N '.apiVersion + " " + .kind' | sort -u > "$TMP/kinds"

# live <fixture> <helm args...>: helm install --dry-run=server against the fixture's cluster, its output in
# $TMP/out; returns helm's status. Run in this shell, never in $(...): the server must not hold the output pipe.
live() {
  local fixture=$1; shift
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null || true
  rm -f "$TMP/port"
  python3 "$ROOT/tests/fake-apiserver.py" "$FIXTURES/$fixture.json" "$TMP/port" "$TMP/kinds" >/dev/null 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 50); do [ -s "$TMP/port" ] && break; sleep 0.1; done
  cat > "$TMP/kubeconfig" <<EOF
apiVersion: v1
kind: Config
clusters: [{name: fake, cluster: {server: "http://127.0.0.1:$(cat "$TMP/port")"}}]
users: [{name: fake, user: {token: fake}}]
contexts: [{name: fake, context: {cluster: fake, user: fake, namespace: axera}}]
current-context: fake
EOF
  KUBECONFIG="$TMP/kubeconfig" helm install axera-force "$CHART" -n axera --dry-run=server --disable-openapi-validation \
    "${FILL[@]}" "$@" > "$TMP/out" 2>&1
}

detects() { # <fixture> <distribution> <tc mode> [helm args...]
  local fixture=$1 want=$2 tc=$3; shift 3
  local got gtc
  live "$fixture" "$@" || { fail "$fixture: install dry run failed: $(grep -m1 Error "$TMP/out")"; return; }
  got=$(sed -n 's/^Distribution: \([a-z0-9]*\) (detected).*/\1/p' "$TMP/out")
  gtc=$(sed -n 's/.*name: TC_ATTACH_MODE, value: "\([a-z]*\)".*/\1/p' "$TMP/out" | head -1)
  if [ "$got" = "$want" ] && [ "$gtc" = "$tc" ]; then
    pass "$fixture: detected $got, tcAttachMode $gtc"
  else
    fail "$fixture: detected '$got' with tcAttachMode '$gtc', expected $want with $tc"
  fi
}

refuses() { # <fixture> <words of the reason> [helm args...]
  local fixture=$1 words=$2; shift 2
  if live "$fixture" "$@"; then
    fail "$fixture: installed, but should refuse ($words)"
  elif grep -q "$words" "$TMP/out"; then
    pass "$fixture: refused: $words"
  else
    fail "$fixture: refused for another reason: $(grep -m1 -i error "$TMP/out")"
  fi
}

detects gke-dataplane-v2 gke tcx
detects gke-legacy-dataplane gke any
detects anthos-bare-metal anthos tcx
detects eks-plain vanilla any
detects k3s k3s any
detects rke2-on-compute-engine rke2 any
detects kubeadm-on-compute-engine vanilla any
refuses eks-network-policy "Amazon VPC CNI network policy agent"
detects eks-network-policy vanilla tcx --set flow.tcAttachMode=tcx
refuses aks-cilium "DaemonSet cilium"
detects aks-cilium vanilla tcx --set flow.tcAttachMode=tcx
refuses gke-dataplane-v2 "anetd" --set flow.tcAttachMode=any
live gke-legacy-dataplane || true
grep -q 's="/procRoot/1/root/run/containerd/containerd.sock"' "$TMP/out" \
  && pass "gke takes the containerd socket hint" || fail "gke has no containerd socket hint"
live gke-legacy-dataplane --set auditForwarder.enabled=true --set auditForwarder.targetUri=https://x/api/ingest/audit \
  --set auditForwarder.ingestToken.secretName=t || true
grep -q "not supported on GKE" "$TMP/out" && pass "gke refuses the audit forwarder" || fail "gke did not refuse the audit forwarder"

# ---- Against the published archive ------------------------------------------------------------------------
if [ -n "$AGAINST" ]; then
  for ci in "$CHART"/ci/*-values.yaml; do
    name=$(basename "$ci")
    d=$(yq -r '.global.distribution' "$ci")
    if [ "$d" = "gke" ]; then
      echo "skip: $name: distribution gke is new in this release"
      continue
    fi
    helm template axera-force "$AGAINST" -n axera -f "$ci" | yq -o=json -I=0 '.' > "$TMP/old"
    render -f "$ci" | yq -o=json -I=0 '.' > "$TMP/new"
    if python3 - "$TMP/old" "$TMP/new" <<'PY'
import json, sys
def docs(p):
    return [json.loads(l) for l in open(p) if l.strip() and l.strip() != "null"]
old, new = docs(sys.argv[1]), docs(sys.argv[2])
for d in new:
    if d.get("kind") == "DaemonSet" and d["metadata"]["name"] == "axera-agent":
        d["spec"]["template"]["spec"].pop("affinity", None)
sys.exit(0 if old == new else 1)
PY
    then
      pass "$name: renders what $(basename "$AGAINST") renders, the agent's affinity aside"
    else
      fail "$name: renders more than the agent's affinity differently from $(basename "$AGAINST")"
    fi
  done
fi

[ "$FAILED" = 0 ] && echo "all scheduling checks passed" || { echo "scheduling checks FAILED" >&2; exit 1; }
