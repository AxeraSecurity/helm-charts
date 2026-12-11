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
PARTIAL_SHA256=c24b252c34294030682d70e4b927a5c4558543be2d36e0aaf50e36fcd871c205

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
# PR 15 V42: Route, with the CRD's words; and, in this chart alone, only on OpenShift.
OS=(--set global.distribution=openshift)
RT=(--set kafka.remoteAccess.enabled=true --set kafka.remoteAccess.serviceType=Route --set 'kafka.remoteAccess.users={cluster-a}')
refused "Route needs securityProtocol Ssl or SaslSsl" "${OS[@]}" "${RT[@]}" --set kafka.remoteAccess.advertisedHost=kafka.example.com --set kafka.remoteAccess.securityProtocol=Plaintext
refused "Route needs securityProtocol Ssl or SaslSsl" "${OS[@]}" "${RT[@]}" --set kafka.remoteAccess.advertisedHost=kafka.example.com --set kafka.remoteAccess.securityProtocol=SaslPlaintext
refused "Route needs advertisedHost as a lower-case DNS name, not an IPv4 address" "${OS[@]}" "${RT[@]}" --set kafka.remoteAccess.advertisedHost=192.0.2.10
refused "Route needs advertisedHost as a lower-case DNS name, not an IPv4 address" "${OS[@]}" "${RT[@]}" --set kafka.remoteAccess.advertisedHost=Kafka.example.com
refused "kafka.remoteAccess.serviceType=Route needs OpenShift" --set global.distribution=k3s "${RT[@]}" --set kafka.remoteAccess.advertisedHost=kafka.example.com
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

# 3. On: each distribution, protocol and Service type (KF3 onward).
ONCASES="$WORK/oncases"
: > "$ONCASES"
for d in openshift k3s rke2 anthos vanilla; do
  extra=(--set "global.distribution=$d" "${FIXED[@]}")
  [ "$d" = anthos ] && extra+=("${ANTHOS[@]}")
  for mode in Plaintext Ssl SaslPlaintext SaslSsl; do
    for st in NodePort LoadBalancer; do
      users=()
      case $mode in Sasl*) users=(--set 'kafka.remoteAccess.users={cluster-a,cluster-b}') ;; esac
      name="$d.$mode.$st"
      args=("${extra[@]}" --set kafka.remoteAccess.enabled=true --set kafka.remoteAccess.advertisedHost=kafka.example.com
        --set "kafka.remoteAccess.securityProtocol=$mode" --set "kafka.remoteAccess.serviceType=$st"
        --set kafka.remoteAccess.nodePort=30095 --set kafka.remoteAccess.port=443
        --set-string 'kafka.remoteAccess.serviceAnnotations.example\.com/internal=true'
        --set 'kafka.remoteAccess.loadBalancerSourceRanges={198.51.100.0/24}' "${users[@]}")
      render "$CHART" "$WORK/out/$name.on" "${args[@]}" || fail=1
      printf '%s\t%s\t%s\t%s\n' "$name" "$d" "$mode" "$st" >> "$ONCASES"
      { printf '%s' "$name"; printf '\t%s' "${args[@]}"; printf '\n'; } >> "$WORK/onargs"
    done
  done
  # The policy's own condition: never under kafkaClients.unrestricted (no policy selects Kafka there) or with the
  # policies off; on with hostNetwork false and no clients.
  P=(--set kafka.remoteAccess.enabled=true --set kafka.remoteAccess.advertisedHost=192.0.2.10 --set kafka.remoteAccess.securityProtocol=Plaintext)
  render "$CHART" "$WORK/out/$d.unrestricted.on" "${extra[@]}" "${P[@]}" --set networkPolicies.kafkaClients.unrestricted=true || fail=1
  render "$CHART" "$WORK/out/$d.unrestricted.off" "${extra[@]}" --set networkPolicies.kafkaClients.unrestricted=true || fail=1
  render "$CHART" "$WORK/out/$d.nopolicies.on" "${extra[@]}" "${P[@]}" --set networkPolicies.enabled=false || fail=1
  render "$CHART" "$WORK/out/$d.nohostnet.on" "${extra[@]}" "${P[@]}" --set networkPolicies.kafkaClients.hostNetwork=false || fail=1
  # KF4: the customer's own certificate, and installs whose Secrets are created outside the chart.
  T=(--set kafka.remoteAccess.enabled=true --set kafka.remoteAccess.advertisedHost=192.0.2.10 --set 'kafka.remoteAccess.users={cluster-a}')
  render "$CHART" "$WORK/out/$d.own.on" "${extra[@]}" "${T[@]}" --set kafka.remoteAccess.tls.secretName=kafka-remote-own || fail=1
  render "$CHART" "$WORK/out/$d.nocreate.on" "${extra[@]}" "${T[@]}" --set secrets.create=false || fail=1
done
python3 -I - "$WORK/out" "$ONCASES" <<'PY' || fail=1
import json, os, sys
out, cases = sys.argv[1], sys.argv[2]
def docs(path):
    return [d for d in (json.loads(l) for l in open(path) if l.strip()) if isinstance(d, dict)]
def find(ds, kind, name):
    m = [d for d in ds if d.get("kind") == kind and d.get("metadata", {}).get("name") == name]
    return m[0] if len(m) == 1 else None
proto = {"Plaintext": "PLAINTEXT", "Ssl": "SSL", "SaslPlaintext": "SASL_PLAINTEXT", "SaslSsl": "SASL_SSL"}
failures, n = [], 0
for line in open(cases):
    name, dist, mode, st = line.rstrip("\n").split("\t")
    n += 1
    ds = docs(f"{out}/{name}.on.jsonl")
    sts = find(ds, "StatefulSet", "kafka")
    pod = sts["spec"]["template"]["spec"]
    kafka = [c for c in pod["containers"] if c["name"] == "kafka"][0]
    env = {}
    for e in kafka["env"]:
        if e["name"] in env:
            failures.append(f"{name}: {e['name']} set twice")
        env[e["name"]] = e.get("value")
    port = "30095" if st == "NodePort" else "443"
    want = {
        "KAFKA_LISTENERS": "PLAINTEXT://0.0.0.0:9092,CONTROLLER://0.0.0.0:9093,REMOTE://0.0.0.0:9094",
        "KAFKA_LISTENER_SECURITY_PROTOCOL_MAP": "PLAINTEXT:PLAINTEXT,CONTROLLER:PLAINTEXT,REMOTE:" + proto[mode],
        "KAFKA_INTER_BROKER_LISTENER_NAME": "PLAINTEXT",
    }
    for k, v in want.items():
        if env.get(k) != v:
            failures.append(f"{name}: {k} = {env.get(k)!r}, want {v!r}")
    adv = env.get("KAFKA_ADVERTISED_LISTENERS") or ""
    if not (adv.startswith("PLAINTEXT://kafka.axera-central.svc.") and adv.endswith(":9092,REMOTE://kafka.example.com:" + port)):
        failures.append(f"{name}: KAFKA_ADVERTISED_LISTENERS = {adv!r}")
    for l in (env["KAFKA_LISTENERS"] + "," + adv).split(","):
        ln = l.split("://")[0]
        if "SSL" in ln or "SASL_" in ln:
            failures.append(f"{name}: listener name {ln}")
    remote = [p for p in kafka.get("ports", []) if p.get("name") == "remote"]
    if [p.get("containerPort") for p in remote] != [9094]:
        failures.append(f"{name}: container port remote {remote}")
    for probe in ("readinessProbe", "livenessProbe"):
        if kafka.get(probe, {}).get("tcpSocket", {}).get("port") != 9092:
            failures.append(f"{name}: {probe} not on 9092")
    if pod.get("automountServiceAccountToken") is not False:
        failures.append(f"{name}: the Kafka pod mounts a service-account token")
    svc = find(ds, "Service", "kafka-remote")
    if not svc:
        failures.append(f"{name}: no Service kafka-remote"); continue
    sp = svc["spec"]
    if sp.get("type") != st or sp.get("externalTrafficPolicy") != "Cluster" or sp.get("selector") != {"app": "kafka"}:
        failures.append(f"{name}: Service {sp.get('type')} {sp.get('externalTrafficPolicy')} {sp.get('selector')}")
    if (svc["metadata"].get("annotations") or {}).get("example.com/internal") != "true":
        failures.append(f"{name}: Service annotations {svc['metadata'].get('annotations')}")
    ports = sp.get("ports") or []
    if st == "NodePort":
        if ports != [{"name": "remote", "port": 9094, "targetPort": 9094, "nodePort": 30095, "protocol": "TCP"}] or "loadBalancerSourceRanges" in sp:
            failures.append(f"{name}: Service {ports} {sp.get('loadBalancerSourceRanges')}")
    elif ports != [{"name": "remote", "port": 443, "targetPort": 9094, "protocol": "TCP"}] or sp.get("loadBalancerSourceRanges") != ["198.51.100.0/24"]:
        failures.append(f"{name}: Service {ports} {sp.get('loadBalancerSourceRanges')}")
    if not find(ds, "Service", "kafka"):
        failures.append(f"{name}: Service kafka is gone")
    np = find(ds, "NetworkPolicy", "allow-remote-agents-to-kafka")
    if not np or np["spec"] != {"podSelector": {"matchLabels": {"app": "kafka"}}, "ingress": [{"ports": [{"protocol": "TCP", "port": 9094}]}], "policyTypes": ["Ingress"]}:
        failures.append(f"{name}: allow-remote-agents-to-kafka {np and np['spec']}")
    if not find(ds, "NetworkPolicy", "allow-agents-to-kafka"):
        failures.append(f"{name}: allow-agents-to-kafka (9092) is gone")
    # KF4: the certificate, the init step and the start wrapper, only with Ssl and SaslSsl.
    tls = mode in ("Ssl", "SaslSsl")
    init = [c for c in pod.get("initContainers", []) if c["name"] == "copy-config"][0]
    script = " ".join(init.get("command", []))
    vols = {v["name"]: v for v in pod.get("volumes", [])}
    ann = (sts["spec"]["template"]["metadata"].get("annotations") or {})
    secrets = {d["metadata"]["name"]: d for d in ds if d.get("kind") == "Secret" and d["metadata"]["name"].startswith("kafka-remote-")}
    tlsSecret = secrets.get("kafka-remote-tls")
    got = {
        "Secret kafka-remote-ca": "kafka-remote-ca" in secrets,
        "Secret kafka-remote-tls": tlsSecret is not None,
        "the key store variables": env.get("KAFKA_LISTENER_NAME_REMOTE_SSL_KEYSTORE_TYPE") == "PEM"
            and env.get("KAFKA_LISTENER_NAME_REMOTE_SSL_KEYSTORE_LOCATION") == "/opt/kafka/config/remote-tls/keystore.pem",
        "the init step": "openssl pkey" in script and script.rstrip().endswith("exit 0") and script.index("cp -RL") < script.index("set +e"),
        "the init step's mount": any(m.get("name") == "kafka-remote-tls" and m.get("readOnly") for m in init.get("volumeMounts", [])),
        "the start wrapper": (kafka.get("args") or [None])[0] == "bash" and kafka["args"][-1].rstrip().endswith("exec /etc/kafka/docker/run"),
        "the optional Secret volume": vols.get("kafka-remote-tls", {}).get("secret") == {"secretName": "kafka-remote-tls", "optional": True},
        "checksum/kafka-remote-tls": "checksum/kafka-remote-tls" in ann,
    }
    for what, v in got.items():
        if v != tls:
            failures.append(f"{name}: {what} rendered {v}, want {tls}")
    if "command" in kafka:
        failures.append(f"{name}: the kafka container sets command; the image's entrypoint must still run")
    for sname, sd in secrets.items():
        if "stringData" in sd or (sd["metadata"].get("annotations") or {}).get("helm.sh/resource-policy") != "keep":
            failures.append(f"{name}: Secret {sname} is not data-only with helm.sh/resource-policy keep")
    if tls and tlsSecret:
        if sorted(tlsSecret.get("data", {})) != ["ca.crt", "notAfter", "san", "tls.crt", "tls.key"]:
            failures.append(f"{name}: kafka-remote-tls keys {sorted(tlsSecret.get('data', {}))}")
        if sorted(secrets["kafka-remote-ca"].get("data", {})) != ["ca.crt", "ca.key"]:
            failures.append(f"{name}: kafka-remote-ca keys {sorted(secrets['kafka-remote-ca'].get('data', {}))}")
        import hashlib
        if ann.get("checksum/kafka-remote-tls") != hashlib.sha256(tlsSecret["data"]["tls.crt"].encode()).hexdigest():
            failures.append(f"{name}: checksum/kafka-remote-tls is not the sha256 of the rendered tls.crt")
    # KF5: the users (Secret, sidecar, volumes, SASL variables), only with SaslPlaintext and SaslSsl.
    sasl = mode.startswith("Sasl")
    sasl_env = {
        "KAFKA_LISTENER_NAME_REMOTE_SASL_ENABLED_MECHANISMS": "SCRAM-SHA-512",
        "KAFKA_LISTENER_NAME_REMOTE_SCRAM___SHA___512_SASL_JAAS_CONFIG": "org.apache.kafka.common.security.scram.ScramLoginModule required;",
        "KAFKA_AUTHORIZER_CLASS_NAME": "org.apache.kafka.metadata.authorizer.StandardAuthorizer",
        "KAFKA_SUPER_USERS": "User:ANONYMOUS",
        "KAFKA_CONNECTIONS_MAX_REAUTH_MS": "600000",
    }
    side = [c for c in pod["containers"] if c["name"] == "kafka-users"]
    got = {
        "the SASL variables": all(env.get(k) == v for k, v in sasl_env.items()),
        "Secret kafka-remote-users": "kafka-remote-users" in secrets,
        "the kafka-users sidecar": bool(side),
        "the users volume": vols.get("kafka-remote-users", {}).get("secret") == {"secretName": "kafka-remote-users", "optional": True},
        "the sidecar's memory volume": vols.get("kafka-users-tmp", {}).get("emptyDir", {}).get("medium") == "Memory",
    }
    for what, v in got.items():
        if v != sasl:
            failures.append(f"{name}: {what} rendered {v}, want {sasl}")
    if not sasl and any(k in env for k in sasl_env):
        failures.append(f"{name}: a SASL variable without SASL")
    if sasl and "kafka-remote-users" in secrets:
        data = secrets["kafka-remote-users"].get("data", {})
        import base64, re
        if sorted(data) != ["cluster-a", "cluster-b"] or not all(re.fullmatch(r"[A-Za-z0-9]{32}", base64.b64decode(v).decode()) for v in data.values()):
            failures.append(f"{name}: kafka-remote-users keys {sorted(data)} or a password that is not 32 letters and digits")
    if side:
        c = side[0]
        if c["image"] != kafka["image"] or any(k in c for k in ("livenessProbe", "readinessProbe", "startupProbe", "ports")):
            failures.append(f"{name}: the sidecar has another image or a probe or a port")
        if c["command"][:2] != ["bash", "-c"] or "--add-config-file" not in c["command"][2] or "--add-config " in c["command"][2]:
            failures.append(f"{name}: the sidecar's script does not set passwords from a file")
        if (c.get("securityContext") or {}).get("readOnlyRootFilesystem") != (kafka.get("securityContext") or {}).get("readOnlyRootFilesystem"):
            failures.append(f"{name}: the sidecar's read-only root differs from the broker's")
        if c["resources"] != {"requests": {"cpu": "10m", "memory": "128Mi"}, "limits": {"memory": "576Mi"}}:
            failures.append(f"{name}: the sidecar's resources {c['resources']}")
for dist in sorted({l.split("\t")[1] for l in open(cases)}):
    pol = lambda ds: sorted(json.dumps(d, sort_keys=True) for d in ds if d.get("kind") == "NetworkPolicy")
    on, off = docs(f"{out}/{dist}.unrestricted.on.jsonl"), docs(f"{out}/{dist}.unrestricted.off.jsonl")
    if pol(on) != pol(off):
        failures.append(f"{dist}: unrestricted, remote access on changes the NetworkPolicies")
    if any(d.get("kind") == "NetworkPolicy" for d in docs(f"{out}/{dist}.nopolicies.on.jsonl")):
        failures.append(f"{dist}: policies off renders a NetworkPolicy")
    own = docs(f"{out}/{dist}.own.on.jsonl")
    if any(d.get("kind") == "Secret" and d["metadata"]["name"] in ("kafka-remote-ca", "kafka-remote-tls") for d in own):
        failures.append(f"{dist}: tls.secretName set still renders kafka-remote-ca or kafka-remote-tls")
    opod = find(own, "StatefulSet", "kafka")["spec"]["template"]["spec"]
    if {v["name"]: v for v in opod["volumes"]}.get("kafka-remote-tls", {}).get("secret") != {"secretName": "kafka-remote-own", "optional": True}:
        failures.append(f"{dist}: tls.secretName is not mounted as an optional volume")
    if any(d.get("kind") == "Secret" and d["metadata"]["name"].startswith("kafka-remote-") for d in docs(f"{out}/{dist}.nocreate.on.jsonl")):
        failures.append(f"{dist}: secrets.create=false renders a kafka-remote Secret")
    nh = docs(f"{out}/{dist}.nohostnet.on.jsonl")
    if not find(nh, "NetworkPolicy", "allow-remote-agents-to-kafka"):
        failures.append(f"{dist}: hostNetwork false with no clients drops the remote policy")
if failures:
    print("\n".join(failures)); sys.exit(1)
print(f"on: {n} renders as each protocol and Service type asks")
PY

# 3b. PR 15 V42, Route (OpenShift), in SaslSsl and Ssl: a ClusterIP Service, the passthrough Route on advertisedHost
# with the chart's labels and routeAnnotations alone, the broker advertising :443 and otherwise as under NodePort, and
# the router alone admitted to 9094; under kafkaClients.unrestricted, or with the policies off, no policy.
for mode in SaslSsl Ssl; do
  R=(--set global.distribution=openshift "${FIXED[@]}" --set kafka.remoteAccess.enabled=true --set kafka.remoteAccess.advertisedHost=kafka.example.com
    --set "kafka.remoteAccess.securityProtocol=$mode" --set kafka.remoteAccess.nodePort=30095 --set kafka.remoteAccess.port=443
    --set-string 'kafka.remoteAccess.serviceAnnotations.example\.com/internal=true'
    --set 'kafka.remoteAccess.loadBalancerSourceRanges={198.51.100.0/24}' --set 'kafka.remoteAccess.users={cluster-a,cluster-b}')
  render "$CHART" "$WORK/out/route.$mode" "${R[@]}" --set kafka.remoteAccess.serviceType=Route \
    --set-string 'kafka.remoteAccess.routeAnnotations.haproxy\.router\.openshift\.io/ip_whitelist=198.51.100.0/24' || fail=1
  render "$CHART" "$WORK/out/route.$mode.unrestricted" "${R[@]}" --set kafka.remoteAccess.serviceType=Route --set networkPolicies.kafkaClients.unrestricted=true || fail=1
  render "$CHART" "$WORK/out/route.$mode.nopolicies" "${R[@]}" --set kafka.remoteAccess.serviceType=Route --set networkPolicies.enabled=false || fail=1
done
python3 -I - "$WORK/out" <<'PY' || fail=1
import base64, json, subprocess, sys
out = sys.argv[1]
def docs(path):
    return [d for d in (json.loads(l) for l in open(path) if l.strip()) if isinstance(d, dict)]
def find(ds, kind, name):
    m = [d for d in ds if d.get("kind") == kind and d.get("metadata", {}).get("name") == name]
    return m[0] if len(m) == 1 else None
def env(ds):
    sts = find(ds, "StatefulSet", "kafka")
    k = [c for c in sts["spec"]["template"]["spec"]["containers"] if c["name"] == "kafka"][0]
    return {e["name"]: e.get("value", json.dumps(e.get("valueFrom"), sort_keys=True)) for e in k["env"]}
failures = []
for mode in ("SaslSsl", "Ssl"):
    ds = docs(f"{out}/route.{mode}.jsonl")
    np_ = docs(f"{out}/openshift.{mode}.NodePort.on.jsonl")
    svc = find(ds, "Service", "kafka-remote")
    s = svc["spec"]
    if s.get("type") != "ClusterIP" or "externalTrafficPolicy" in s or "loadBalancerSourceRanges" in s:
        failures.append(f"{mode}: Service spec {s}")
    if s.get("ports") != [{"name": "remote", "port": 9094, "targetPort": 9094, "protocol": "TCP"}]:
        failures.append(f"{mode}: Service ports {s.get('ports')}")
    r = find(ds, "Route", "kafka-remote")
    if r is None:
        failures.append(f"{mode}: no Route kafka-remote"); continue
    want = {"host": "kafka.example.com", "to": {"kind": "Service", "name": "kafka-remote"},
            "port": {"targetPort": "remote"}, "tls": {"termination": "passthrough"}}
    if r["spec"] != want:
        failures.append(f"{mode}: Route spec {r['spec']}")
    if r["metadata"].get("annotations") != {"haproxy.router.openshift.io/ip_whitelist": "198.51.100.0/24"}:
        failures.append(f"{mode}: Route annotations {r['metadata'].get('annotations')}")
    if r["metadata"].get("labels") != svc["metadata"].get("labels"):
        failures.append(f"{mode}: Route labels differ from the chart's")
    if set(r["metadata"]) - {"name", "namespace", "labels", "annotations"}:
        failures.append(f"{mode}: Route metadata {sorted(r['metadata'])}")
    re_, ne = env(ds), env(np_)
    if not re_.get("KAFKA_ADVERTISED_LISTENERS", "").endswith(",REMOTE://kafka.example.com:443"):
        failures.append(f"{mode}: advertised {re_.get('KAFKA_ADVERTISED_LISTENERS')}")
    ne["KAFKA_ADVERTISED_LISTENERS"] = ne["KAFKA_ADVERTISED_LISTENERS"].replace(":30095", ":443")
    if re_ != ne:
        failures.append(f"{mode}: the broker's env differs from NodePort's beyond the advertised port: " +
                        ", ".join(sorted(k for k in set(re_) | set(ne) if re_.get(k) != ne.get(k))))
    for label, d in (("Route", ds), ("NodePort", np_)):
        crt = base64.b64decode(find(d, "Secret", "kafka-remote-tls")["data"]["tls.crt"])
        txt = subprocess.run(["openssl", "x509", "-noout", "-subject", "-ext", "subjectAltName", "-nameopt", "multiline"],
                             input=crt, capture_output=True, check=True).stdout.decode()
        cn = [l.split("=", 1)[1].strip() for l in txt.splitlines() if l.strip().startswith("commonName")]
        san = [x.strip() for l in txt.splitlines() for x in l.split(",") if x.strip().startswith(("DNS:", "IP Address:"))]
        if cn != ["kafka.example.com"] or san != ["DNS:kafka.example.com"]:
            failures.append(f"{mode} ({label}): certificate CN {cn}, SAN {san}, want kafka.example.com alone")
    pol = find(ds, "NetworkPolicy", "allow-router-to-kafka-remote")
    if pol is None or find(ds, "NetworkPolicy", "allow-remote-agents-to-kafka") is not None:
        failures.append(f"{mode}: want allow-router-to-kafka-remote in place of allow-remote-agents-to-kafka")
    elif pol["spec"]["ingress"] != [{"from": [{"namespaceSelector": {"matchLabels": {"network.openshift.io/policy-group": "ingress"}}}],
                                     "ports": [{"protocol": "TCP", "port": 9094}]}] or pol["spec"]["podSelector"] != {"matchLabels": {"app": "kafka"}}:
        failures.append(f"{mode}: policy {pol['spec']}")
    for v in ("unrestricted", "nopolicies"):
        d2 = docs(f"{out}/route.{mode}.{v}.jsonl")
        if find(d2, "NetworkPolicy", "allow-router-to-kafka-remote") or find(d2, "NetworkPolicy", "allow-remote-agents-to-kafka"):
            failures.append(f"{mode} ({v}): a remote-access policy renders")
if failures:
    print("\n".join(failures)); sys.exit(1)
print("route: SaslSsl and Ssl render the Service, Route, listener, certificate and policy")
PY

# 3c. NOTES.txt for Route prints the bootstrap address on :443, the way without a CA and, with Ssl, the Route sentence
# of the warning; NodePort prints neither Route line. helm template skips NOTES.txt, so a copy of the chart renders it
# as a ConfigMap's text.
mkdir -p "$WORK/notes" && cp -R "$CHART" "$WORK/notes/axera"
{ printf '{{- define "notesCheck.body" -}}\n'; cat "$CHART/templates/NOTES.txt"; printf '\n{{- end -}}\n'; } > "$WORK/notes/axera/templates/_notes-check.tpl"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: { name: notes-check }\ndata:\n  notes: |\n{{ include "notesCheck.body" . | indent 4 }}\n' \
  > "$WORK/notes/axera/templates/notes-check.yaml"
notes() {
  helm template axera "$WORK/notes/axera" -n axera-central --show-only templates/notes-check.yaml "${FIXED[@]}" \
    --set global.distribution=openshift --set kafka.remoteAccess.enabled=true --set kafka.remoteAccess.advertisedHost=kafka.example.com \
    --set kafka.remoteAccess.nodePort=30095 "$@" 2>/dev/null
}
n=$(notes --set kafka.remoteAccess.serviceType=Route --set kafka.remoteAccess.securityProtocol=Ssl) || err "NOTES (Route, Ssl) fails the render"
grep -qF 'kafka.example.com:443    (Ssl; Service kafka-remote, Route)' <<<"$n" || err "NOTES (Route, Ssl) do not print kafka.example.com:443"
grep -qF 'kafka.insecureSkipVerify: true (no kafka-ca Secret)' <<<"$n" || err "NOTES (Route) do not name insecureSkipVerify"
grep -qF "On a Route, Ssl has no login" <<<"$n" || err "NOTES (Route, Ssl) lack the Route sentence of the warning"
n=$(notes --set kafka.remoteAccess.serviceType=Route --set 'kafka.remoteAccess.users={cluster-a}') || err "NOTES (Route, SaslSsl) fails the render"
grep -qF 'kafka.example.com:443    (SaslSsl; Service kafka-remote, Route)' <<<"$n" || err "NOTES (Route, SaslSsl) do not print kafka.example.com:443"
n=$(notes --set kafka.remoteAccess.securityProtocol=Ssl) || err "NOTES (NodePort, Ssl) fails the render"
grep -qF 'kafka.example.com:30095    (Ssl; Service kafka-remote, NodePort)' <<<"$n" || err "NOTES (NodePort) do not print kafka.example.com:30095"
grep -qE "Through Route|On a Route" <<<"$n" && err "NOTES (NodePort) print a Route line"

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
  # PR 15 V42: NodePort and LoadBalancer, in each protocol and distribution, render what the archive renders.
  while IFS=$'\t' read -r -a row; do
    name=${row[0]}; args=("${row[@]:1}")
    render "$WORK/archive/axera" "$WORK/out/$name.onarchive" "${args[@]}" || fail=1
    printf '%s\n' "$name" >> "$WORK/onnames"
  done < "$WORK/onargs"
  python3 -I - "$WORK/out" "$CASES" "$WORK/onnames" <<'PY' || fail=1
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
        if d.get("kind") == "StatefulSet":
            ann = d.get("spec", {}).get("template", {}).get("metadata", {}).get("annotations") or {}
            if "checksum/kafka-remote-tls" in ann:
                ann["checksum/kafka-remote-tls"] = "-"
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
on_n = 0
for name in [l.strip() for l in open(sys.argv[3]) if l.strip()]:
    got, base = docs(f"{out}/{name}.on.jsonl"), docs(f"{out}/{name}.onarchive.jsonl")
    if base is None or got is None:
        failures.append(f"{name} (on): not rendered"); continue
    on_n += 1
    a, b = norm(got), norm(base)
    if a != b:
        here = [json.loads(x) for x in a if x not in b]
        failures.append(f"{name} (on): differs from the archive: " +
                        ", ".join(f"{o.get('kind')}/{o.get('metadata', {}).get('name')}" for o in here[:4]))
if failures:
    print("\n".join(failures)); sys.exit(1)
print(f"off: {n} renders equal the archive (Secret values aside); NodePort and LoadBalancer: {on_n} equal it too")
PY
fi

# 4. The remote cluster's agent example renders, pointed at the remote listener with SCRAM-SHA-512.
FORCE="$ROOT/charts/axera-force"
if ex=$(helm template axera-force "$FORCE" -n axera -f "$FORCE/examples/values-remote-bundled-kafka.yaml" \
      --set podCIDR=10.128.0.0/14 2>/dev/null); then
  grep -q 'kafka.example.com:30094' <<<"$ex" || err "the agent example does not dial kafka.example.com:30094"
  grep -q 'SCRAM-SHA-512' <<<"$ex" || err "the agent example does not log in with SCRAM-SHA-512"
else
  err "charts/axera-force/examples/values-remote-bundled-kafka.yaml fails the render"
fi
# PR 15 V42: through a Route without a CA: insecureSkipVerify, createSecret false, :443, in Ssl and SaslSsl: neither writer
# reads a CA and no CA is mounted, so the remote cluster needs no kafka-ca.
for mode in Ssl SaslSsl; do
  if ex=$(helm template axera-force "$FORCE" -n axera -f "$FORCE/examples/values-remote-bundled-kafka.yaml" --set podCIDR=10.128.0.0/14 \
        --set kafka.bootstrapServers=kafka.example.com:443 --set "kafka.securityProtocol=$mode" --set kafka.insecureSkipVerify=true 2>/dev/null); then
    grep -q 'kafka.example.com:443' <<<"$ex" || err "skip-verify ($mode): the agent does not dial kafka.example.com:443"
    grep -qE 'caCertPath|ssl\.ca\.location' <<<"$ex" && err "skip-verify ($mode): a writer reads a CA"
    grep -q 'certificate.verification false' <<<"$ex" || err "skip-verify ($mode): the shipper still verifies"
    [ "$(yq 'select(.kind=="DaemonSet") | .spec.template.spec.volumes[] | select(.secret.secretName=="kafka-ca") | .name' <<<"$ex")" = "" ] \
      || err "skip-verify ($mode): the DaemonSet mounts kafka-ca"
  else
    err "skip-verify ($mode): the agent example fails the render"
  fi
done

[ "$fail" = 0 ] && echo "kafka-remote-access: PASS"
exit "$fail"
