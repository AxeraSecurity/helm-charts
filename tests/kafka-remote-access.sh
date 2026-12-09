#!/usr/bin/env bash
# Render checks of the axera chart's kafka.remoteAccess: agents on other clusters writing to the in-cluster Kafka
# through a second listener (off by default).
#
#   tests/kafka-remote-access.sh                       # the checks below, on every distribution
#   tests/kafka-remote-access.sh --against <axera.tgz>  # also: off (absent, false, or false with every field set)
#                                                       # renders what the archive renders, generated Secret values
#                                                       # set aside (each Secret's name and keys compared)
#
# Checks: templates/_kafka-remote.tpl is the copy the operator carries (its sha256, pinned in both repositories);
# remote access is off by default; each rule of the operator's CRD fails the render here, with the same words.
# Needs helm 3, yq v4 (github.com/mikefarah/yq) and python3. Renders only (helm template): no cluster is contacted.
# The output names objects and keys, never a Secret's value.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHART="$ROOT/charts/axera"
AGAINST=""
if [ "${1:-}" = "--against" ]; then
  [ -n "${2:-}" ] || { echo "usage: $0 [--against <chart archive at the base>]" >&2; exit 2; }
  AGAINST=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
  [ -f "$AGAINST" ] || { echo "no such archive: $2" >&2; exit 2; }
fi
for tool in helm yq python3 shasum; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
done

# The operator's internal/chart/kafka_remote_access_render_test.go pins the same bytes: change both copies together.
PARTIAL_SHA256=4bba5b3dd7a2a13d73894ec1acee8c00357165e14296cdfd7f9b5f35adad0766

export KUBECONFIG=/dev/null
WORK=$(mktemp -d "${TMPDIR:-/tmp}/axera-kafka-remote.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/values" "$WORK/out"
fail=0
err() { echo "FAIL: $*" >&2; fail=1; }

got=$(shasum -a 256 "$CHART/templates/_kafka-remote.tpl" | cut -d' ' -f1)
[ "$got" = "$PARTIAL_SHA256" ] || err "_kafka-remote.tpl sha256 $got, want $PARTIAL_SHA256 (the operator's copy carries the same constant)"
[ "$(yq -r .kafka.remoteAccess.enabled "$CHART/values.yaml")" = false ] || err "kafka.remoteAccess is not off by default"

FIXED=(--set expose.frontend.host=axera.test.invalid)
ANTHOS=(--set istio.virtualService.gateway=istio-system/axera-gateway)
OPTIONAL=(--set ai.enabled=true --set mcp.enabled=true --set allowDropMonitor.enabled=true --set kafka.enableUI=true)
ON=(--set kafka.remoteAccess.enabled=true --set kafka.remoteAccess.advertisedHost=192.0.2.10 --set 'kafka.remoteAccess.users={cluster-a}')

cat > "$WORK/values/off-every-field.yaml" <<'EOF'
kafka:
  remoteAccess:
    enabled: false
    serviceType: LoadBalancer
    advertisedHost: kafka.example.com
    nodePort: 30095
    port: 443
    serviceAnnotations: { example.com/internal: "true" }
    loadBalancerSourceRanges: [198.51.100.0/24]
    securityProtocol: Ssl
    users: [cluster-a, cluster-b]
    tls: { secretName: kafka-remote-own }
EOF

# 1. Validation: each rule of the CRD, and the schema's.
refused() {
  local want=$1; shift
  local out
  if out=$(helm template axera "$CHART" -n axera-central "${FIXED[@]}" "$@" 2>&1 >/dev/null); then
    err "renders, want it refused ($want): $*"
  elif ! grep -qF -- "$want" <<<"$out"; then
    err "refused without '$want': $* → $(grep -v WARNING <<<"$out" | head -2 | cut -c1-200)"
  fi
}
SCHEMA="values don't meet the specifications of the schema"
refused "it can't be enabled with kafka.external" "${ON[@]}" --set kafka.external=true \
  --set kafka.bootstrapServers=kafka.example.com:9093 --set kafka.saslMechanism=ScramSha512 --set kafka.saslUsername=axera --set kafka.saslPassword=test
refused "needs advertisedHost" --set kafka.remoteAccess.enabled=true --set 'kafka.remoteAccess.users={cluster-a}'
refused "one per remote cluster" --set kafka.remoteAccess.enabled=true --set kafka.remoteAccess.advertisedHost=192.0.2.10
refused "one per remote cluster" --set kafka.remoteAccess.enabled=true --set kafka.remoteAccess.advertisedHost=192.0.2.10 \
  --set kafka.remoteAccess.securityProtocol=SaslPlaintext
for host in https://kafka.example.com kafka.example.com:9094 2001:db8::1 kafka.example.com/x -kafka.example.com; do
  refused "$SCHEMA" "${ON[@]}" --set "kafka.remoteAccess.advertisedHost=$host"
done
refused "$SCHEMA" "${ON[@]}" --set kafka.remoteAccess.serviceType=ClusterIP
refused "$SCHEMA" "${ON[@]}" --set kafka.remoteAccess.securityProtocol=Sasl
refused "$SCHEMA" "${ON[@]}" --set kafka.remoteAccess.nodePort=29999
refused "$SCHEMA" "${ON[@]}" --set kafka.remoteAccess.nodePort=32768
refused "$SCHEMA" "${ON[@]}" --set kafka.remoteAccess.port=0
refused "$SCHEMA" "${ON[@]}" --set kafka.remoteAccess.port=65536
refused "$SCHEMA" "${ON[@]}" --set 'kafka.remoteAccess.users={Cluster-A}'
refused "$SCHEMA" "${ON[@]}" --set 'kafka.remoteAccess.users={cluster-a,cluster-a}'
refused "$SCHEMA" "${ON[@]}" --set "kafka.remoteAccess.users={$(seq -s, -f 'cluster-%g' 1 65)}"
refused "$SCHEMA" "${ON[@]}" --set kafka.remoteAccess.unknown=1
helm template axera "$CHART" -n axera-central "${FIXED[@]}" --set kafka.remoteAccess.enabled=false \
  --set kafka.external=true --set kafka.bootstrapServers=kafka.example.com:9093 --set kafka.saslMechanism=ScramSha512 --set kafka.saslUsername=axera --set kafka.saslPassword=test \
  >/dev/null 2>&1 || err "off with kafka.external fails the render"

# 2. Render inputs: every distribution, with and without the optional workloads.
CASES="$WORK/cases"
: > "$CASES"
case_() {
  local name=$1; shift
  printf '%s' "$name" >> "$CASES"
  printf '\t%s' "$@" >> "$CASES"
  printf '\n' >> "$CASES"
}
for d in openshift k3s rke2 anthos vanilla; do
  extra=(--set "global.distribution=$d" "${FIXED[@]}")
  [ "$d" = anthos ] && extra+=("${ANTHOS[@]}")
  case_ "$d" "${extra[@]}"
  case_ "$d-optional" "${extra[@]}" "${OPTIONAL[@]}"
  case_ "$d-unrestricted" "${extra[@]}" --set networkPolicies.kafkaClients.unrestricted=true
  case_ "$d-no-policies" "${extra[@]}" --set networkPolicies.enabled=false
done

# render <chart> <out> <args...>: one helm template, as one JSON document per line.
render() {
  local chart=$1 out=$2; shift 2
  if ! helm template axera "$chart" -n axera-central "$@" > "$out.yaml" 2> "$out.err"; then
    echo "FAIL render $(basename "$out"): $(grep -v WARNING "$out.err" | tail -3)" >&2
    return 1
  fi
  yq eval-all -o=json -I=0 '.' "$out.yaml" > "$out.jsonl"
}

if [ -n "$AGAINST" ]; then
  mkdir -p "$WORK/archive"
  tar -xzf "$AGAINST" -C "$WORK/archive"
  while IFS=$'\t' read -r -a row; do
    name=${row[0]}; args=("${row[@]:1}")
    render "$WORK/archive/axera" "$WORK/out/$name.archive" "${args[@]}" || fail=1
    render "$CHART" "$WORK/out/$name.absent" "${args[@]}" || fail=1
    render "$CHART" "$WORK/out/$name.false" "${args[@]}" --set kafka.remoteAccess.enabled=false || fail=1
    render "$CHART" "$WORK/out/$name.every-field" "${args[@]}" -f "$WORK/values/off-every-field.yaml" || fail=1
  done < "$CASES"
  python3 -I - "$WORK/out" "$CASES" <<'PY' || fail=1
import json, os, sys
out, cases = sys.argv[1], sys.argv[2]
def docs(path):
    if not os.path.exists(path):
        return None
    return [d for d in (json.loads(l) for l in open(path) if l.strip()) if isinstance(d, dict)]
def labels(o):
    if isinstance(o, dict):
        for k, v in o.items():
            if k == "labels" and isinstance(v, dict):
                yield v
            else:
                yield from labels(v)
    elif isinstance(o, list):
        for v in o:
            yield from labels(v)
def norm(ds):
    keep = []
    for d in ds:
        for l in labels(d):
            if "helm.sh/chart" in l:
                l["helm.sh/chart"] = "axera"
        if d.get("kind") == "Secret":
            # Generated values differ on every render: compare the name, the keys and the rest of the object.
            for f in ("data", "stringData"):
                if isinstance(d.get(f), dict):
                    d[f] = {k: "-" for k in d[f]}
        keep.append(json.dumps(d, sort_keys=True))
    return sorted(keep)
failures, n = [], 0
for name in [l.split("\t")[0] for l in open(cases) if l.strip()]:
    base = docs(f"{out}/{name}.archive.jsonl")
    for off in ("absent", "false", "every-field"):
        got = docs(f"{out}/{name}.{off}.jsonl")
        if base is None or got is None:
            failures.append(f"{name} ({off}): not rendered"); continue
        a, b = norm(got), norm(base)
        n += 1
        if a != b:
            here = [json.loads(x) for x in a if x not in b]
            there = [json.loads(x) for x in b if x not in a]
            failures.append(f"{name} ({off}): differs from the archive: " +
                            ", ".join(f"here {o.get('kind')}/{o.get('metadata', {}).get('name')}" for o in here[:4]) + " " +
                            ", ".join(f"there {o.get('kind')}/{o.get('metadata', {}).get('name')}" for o in there[:4]))
if failures:
    print("\n".join(failures)); sys.exit(1)
print(f"off: {n} renders equal the archive (Secret values aside)")
PY
fi

[ "$fail" = 0 ] && echo "kafka-remote-access: PASS"
exit "$fail"
