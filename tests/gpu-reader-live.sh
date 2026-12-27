#!/usr/bin/env bash
# What helm template cannot show of the axera-force chart's GPU reader: which namespace an install takes from the
# cluster (axeraforce.gpuReader), and what an installer without the right to look gets.
#
#   KUBEBUILDER_ASSETS=<folder with etcd, kube-apiserver and kubectl> tests/gpu-reader-live.sh
#
# Starts a throwaway etcd and kube-apiserver on 127.0.0.1 and installs the chart there: objects are stored, nothing runs
# (no kubelet, no controllers). No other cluster is contacted. Without KUBEBUILDER_ASSETS it says so and passes.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHART="$ROOT/charts/axera-force"
A=${KUBEBUILDER_ASSETS:-}
if [ -z "$A" ]; then echo "skipped: KUBEBUILDER_ASSETS is not set"; exit 0; fi
for tool in helm yq openssl curl; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
done

export KUBECONFIG=/dev/null
T=$(mktemp -d); chmod 700 "$T"
pids=()
# Killed outright: asked to stop, the API server waits for minutes on an etcd that has already gone. Nothing is kept.
stop() { [ ${#pids[@]} -eq 0 ] || kill -9 "${pids[@]}" 2>/dev/null || true; wait 2>/dev/null || true; rm -rf "$T"; }
trap stop EXIT

fail=0
err() { echo "FAIL: $*" >&2; fail=1; }
is() { [ "$2" = "$3" ] || err "$1: got '$2', want '$3'"; }

# --- the API server ---------------------------------------------------------------------------------------------------
free_port() { local p; while :; do p=$((20000 + RANDOM % 20000)); (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null || { echo "$p"; return; }; done; }
CLIENT=$(free_port); PEER=$(free_port); API=$(free_port)
ADMIN=$(openssl rand -hex 24); NARROW=$(openssl rand -hex 24); NONODES=$(openssl rand -hex 24)
printf '%s,admin,admin,system:masters\n%s,narrow,narrow\n%s,nonodes,nonodes\n' "$ADMIN" "$NARROW" "$NONODES" > "$T/tokens"
openssl genrsa -out "$T/sa.key" 2048 2>/dev/null

"$A/etcd" --data-dir "$T/etcd" --unsafe-no-fsync --log-level error \
  --listen-client-urls "http://127.0.0.1:$CLIENT" --advertise-client-urls "http://127.0.0.1:$CLIENT" \
  --listen-peer-urls "http://127.0.0.1:$PEER" --initial-advertise-peer-urls "http://127.0.0.1:$PEER" \
  --initial-cluster "default=http://127.0.0.1:$PEER" > "$T/etcd.log" 2>&1 & pids+=($!)
"$A/kube-apiserver" --etcd-servers "http://127.0.0.1:$CLIENT" --bind-address 127.0.0.1 --secure-port "$API" \
  --cert-dir "$T/certs" --service-cluster-ip-range 10.0.0.0/24 --authorization-mode RBAC --token-auth-file "$T/tokens" \
  --service-account-issuer https://kubernetes.default.svc --service-account-key-file "$T/sa.key" \
  --service-account-signing-key-file "$T/sa.key" --disable-admission-plugins ServiceAccount > "$T/api.log" 2>&1 & pids+=($!)

config() { # <file> <token>
  cat > "$1" <<EOF
apiVersion: v1
kind: Config
clusters: [{ name: c, cluster: { server: "https://127.0.0.1:$API", insecure-skip-tls-verify: true } }]
users: [{ name: u, user: { token: "$2" } }]
contexts: [{ name: x, context: { cluster: c, user: u } }]
current-context: x
EOF
  chmod 600 "$1"
}
config "$T/admin" "$ADMIN"; config "$T/narrow" "$NARROW"; config "$T/nonodes" "$NONODES"
k() { "$A/kubectl" --kubeconfig "$T/admin" "$@"; }
for _ in $(seq 1 120); do
  [ "$(k get --raw /readyz 2>/dev/null || true)" = ok ] && break
  kill -0 "${pids[@]}" 2>/dev/null || { echo "the API server did not start:" >&2; tail -5 "$T/api.log" "$T/etcd.log" >&2; exit 2; }
  sleep 0.5
done
[ "$(k get --raw /readyz)" = ok ]
until k get namespace kube-system >/dev/null 2>&1; do sleep 0.2; done

# --- the chart --------------------------------------------------------------------------------------------------------
IMAGE=registry.example.com/axera/gpu-reader:test
plain() { # <admin|narrow|nonodes> <helm arguments…>: installs or upgrades release "force"; prints the notes, or helm's error
  local who=$1; shift
  helm --kubeconfig "$T/$who" upgrade --install force "$CHART" -n axera --create-namespace -f "$CHART/ci/vanilla-values.yaml" \
    --set "images.gpuReader=$IMAGE" "$@" 2>&1 | grep -v '^WARNING: Kubernetes configuration' || true
}
as() { local who=$1; shift; plain "$who" --set gpu.enabled=true "$@"; }  # the same, with the reader asked for
# The namespace the stored reader reads, "" without a reader, and where its Role is.
reads() {
  k -n axera get deployment axera-gpu-reader --ignore-not-found -o yaml \
    | yq -r '.spec.template.spec.containers[] | select(.name=="reader") | .env[] | select(.name=="GPU_OPERATOR_NAMESPACE") | .value'
}
role_in() { k get role -A -o yaml | yq -r '[.items[] | select(.metadata.name=="axera-gpu-reader-axera") | .metadata.namespace] | join(",")'; }
policy() { # <name> <namespace in its status> <state>
  k apply -f - >/dev/null <<EOF
apiVersion: nvidia.com/v1
kind: ClusterPolicy
metadata: { name: $1 }
status: { namespace: "$2", state: "$3" }
EOF
}

refuses() { # <what> <output> <text>: the upgrade was refused, and helm's error says why
  if grep -q "STATUS: deployed" <<< "$2"; then err "$1: not refused"; fi
  grep -qF "gpu.enabled is true, but the GPU reader cannot be installed: $3" <<< "$2" || err "$1: the reason is not told: $(tail -3 <<< "$2")"
}

# 1. A cluster without the GPU Operator: no reader. By default nothing about it in the notes unless a node has GPUs;
#    asked for, the upgrade is refused and says why.
out=$(plain admin)
is "by default, no GPU Operator" "$(reads)$(role_in)" ""
grep -q "STATUS: deployed" <<< "$out" || err "the chart does not install: $(tail -3 <<< "$out")"
if grep -qi gpu <<< "$out"; then err "no GPU, but the notes speak of it"; fi
out=$(as admin)
is "no GPU Operator" "$(reads)$(role_in)" ""
refuses "no GPU Operator" "$out" "gpu.namespace is empty, and no NVIDIA GPU Operator was found"
k apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: Node
metadata: { name: gpu-1, labels: { kubernetes.io/arch: amd64, kubernetes.io/os: linux } }
EOF
k patch node gpu-1 --subresource=status --type=merge -p '{"status":{"capacity":{"nvidia.com/gpu":"4"}}}' >/dev/null
grep -qF "1 node(s) of this cluster have NVIDIA GPUs. The GPU reader sends their readings to Axera." <<< "$(plain admin)" \
  || err "a node has GPUs and nothing is read: the notes do not say so"
k patch node gpu-1 --subresource=status --type=merge -p '{"status":{"capacity":{"nvidia.com/gpu":"0"}}}' >/dev/null
if grep -qF "have NVIDIA GPUs" <<< "$(plain admin)"; then err "a node with 0 GPUs counts as one with GPUs"; fi

# 2. A namespace that merely has the usual name is never taken: whoever may create namespaces chooses their names.
k create namespace gpu-operator >/dev/null
k apply -f - >/dev/null <<'EOF'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: { name: clusterpolicies.nvidia.com }
spec:
  group: nvidia.com
  scope: Cluster
  names: { kind: ClusterPolicy, listKind: ClusterPolicyList, plural: clusterpolicies, singular: clusterpolicy }
  versions:
    - name: v1
      served: true
      storage: true
      schema: { openAPIV3Schema: { type: object, x-kubernetes-preserve-unknown-fields: true } }
EOF
k wait --for=condition=Established crd/clusterpolicies.nvidia.com --timeout=30s >/dev/null
out=$(as admin)
is "a namespace called gpu-operator, no ClusterPolicy" "$(reads)$(role_in)" ""
refuses "a namespace called gpu-operator, no ClusterPolicy" "$out" "gpu.namespace is empty, and no ClusterPolicy (nvidia.com/v1) was found"

# 3. The namespace that the ClusterPolicy names; one marked "ignored" does not count, whatever its name sorts to.
k create namespace nvidia-gpu >/dev/null
policy a-second gpu-operator ignored
policy cluster-policy nvidia-gpu ready
plain admin >/dev/null
is "a GPU Operator, and nobody asked for the reader" "$(reads)$(role_in)" ""
out=$(as admin)
is "the ClusterPolicy's namespace" "$(reads)|$(role_in)" "nvidia-gpu|nvidia-gpu"
grep -qF "reads the DCGM exporters in namespace nvidia-gpu every 30 seconds" <<< "$out" || err "the notes do not name the namespace read"

# 4. gpu.namespace wins; one that does not exist is refused, and what runs stays as it was.
as admin --set gpu.namespace=gpu-operator >/dev/null
is "gpu.namespace" "$(reads)|$(role_in)" "gpu-operator|gpu-operator"
out=$(as admin --set gpu.namespace=typo)
is "gpu.namespace that does not exist" "$(reads)|$(role_in)" "gpu-operator|gpu-operator"
refuses "gpu.namespace that does not exist" "$out" "namespace typo (gpu.namespace) is not on this cluster"

# 5. An installer who may not list ClusterPolicies: refused with the resource's name, and the release stays as it was;
#    without the reader, and with gpu.namespace, there is no lookup.
k apply -f - >/dev/null <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: narrow }
rules:
  - apiGroups: ["", apps, rbac.authorization.k8s.io, apiextensions.k8s.io, cilium.io, policy, batch, networking.k8s.io, admissionregistration.k8s.io]
    resources: ["*"]
    verbs: ["*"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: narrow }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: narrow }
subjects: [{ apiGroup: rbac.authorization.k8s.io, kind: User, name: narrow }]
EOF
as admin >/dev/null
out=$(as narrow)
grep -qF "clusterpolicies.nvidia.com is forbidden" <<< "$out" || err "a refused lookup is not named: $(tail -3 <<< "$out")"
is "after a refused upgrade" "$(reads)|$(role_in)" "nvidia-gpu|nvidia-gpu"
out=$(plain narrow)
grep -q "STATUS: deployed" <<< "$out" || err "without the reader there is still a lookup: $(tail -3 <<< "$out")"
is "no longer asked for" "$(reads)$(role_in)" ""
as narrow --set gpu.namespace=nvidia-gpu >/dev/null
is "gpu.namespace without the lookup" "$(reads)|$(role_in)" "nvidia-gpu|nvidia-gpu"

# 6. The hint about GPU nodes costs no right: an installer who may not list Nodes installs where nothing else needs them.
k apply -f - >/dev/null <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: { name: nonodes }
rules:
  - apiGroups: [""]
    resources: [namespaces, serviceaccounts, secrets, configmaps, services, pods, persistentvolumeclaims, events]
    verbs: ["*"]
  - apiGroups: [apps, rbac.authorization.k8s.io, apiextensions.k8s.io, cilium.io, policy, batch, networking.k8s.io, admissionregistration.k8s.io]
    resources: ["*"]
    verbs: ["*"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: { name: nonodes }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: nonodes }
subjects: [{ apiGroup: rbac.authorization.k8s.io, kind: User, name: nonodes }]
EOF
out=$(plain nonodes --set requireAmd64=false)
grep -q "STATUS: deployed" <<< "$out" || err "without the reader a right to list Nodes is needed: $(tail -3 <<< "$out")"

# 7. A namespace that is being deleted takes no new objects: refused too, and the running reader stays.
as admin >/dev/null
k delete namespace nvidia-gpu --wait=false >/dev/null
out=$(as admin)
is "a namespace being deleted" "$(reads)" "nvidia-gpu"
refuses "a namespace being deleted" "$out" "gpu.namespace is empty, and no ClusterPolicy (nvidia.com/v1) was found"

[ "$fail" -eq 0 ] && echo "ok: the GPU reader on a live API server"
exit "$fail"
