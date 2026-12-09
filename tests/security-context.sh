#!/usr/bin/env bash
# Render checks of the axera chart's security contexts: a read-only root filesystem for every container and the
# container runtime's default seccomp profile for every pod (podSecurity.readOnlyRootFilesystem and
# podSecurity.seccompProfile).
#
#   tests/security-context.sh                          # checks charts/axera, switches on and off
#   tests/security-context.sh --against axera-3.4.0.tgz  # both switches off must render what the archive renders,
#                                                        # the shipped SQL aside (taken from the archive)
#
# Needs helm 3, yq v4 (github.com/mikefarah/yq) and python3. Renders only (helm template): no cluster is
# contacted. Every input is rendered for each distribution (openshift, k3s, rke2, anthos, vanilla): the defaults,
# every optional workload on, and that plus Kerberos; then every profile and example, with its "<<< FILL"
# placeholders filled in a scratch copy. Overlays render on top of the defaults.
#
# With the switches on (the defaults) it asserts that:
#   - every container (init containers, Jobs and the helm test pod included) has readOnlyRootFilesystem: true,
#     except the containers listed in WRITABLE_ROOT below;
#   - off OpenShift, every pod asks for seccompProfile RuntimeDefault;
#   - on OpenShift, no pod asks for a pod-level seccompProfile, and the SCC, when rendered, lists runtime/default.
# Every render: each mount names a volume of its pod, and no volume name or mount path repeats.
# With both off it asserts that no pod sets a pod-level seccompProfile, that the SCC lists no seccompProfiles and
# that no container sets readOnlyRootFilesystem: true.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHART="$ROOT/charts/axera"
AGAINST=""
if [ "${1:-}" = "--against" ]; then
  [ -n "${2:-}" ] || { echo "usage: $0 [--against <published chart archive>]" >&2; exit 2; }
  AGAINST=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
  [ -f "$AGAINST" ] || { echo "no such archive: $2" >&2; exit 2; }
fi
for tool in helm yq python3; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
done

# A container that writes inside a directory its image fills keeps a writable root: an emptyDir there would hide
# the image's files. One per line: <workload>/<container>, the image it applies to (a substring, * for any) and
# the write it serves.
WRITABLE_ROOT='
frontend/frontend        *                    writes /app/public/env.js at start (inside /app, which the image fills)
postgres-app/postgres    rhel9/postgresql-    the rhel image writes passwd and its config into its home, /var/lib/pgsql
postgres-radar/postgres  rhel9/postgresql-    (the same)
'

# Never the user's cluster: helm template only renders, but an empty kubeconfig makes sure.
export KUBECONFIG=/dev/null
WORK=$(mktemp -d "${TMPDIR:-/tmp}/axera-security-context.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/values" "$WORK/out"

FIXED=(--set expose.frontend.host=axera.test.invalid)
ANTHOS=(--set istio.virtualService.gateway=istio-system/axera-gateway)
OPTIONAL=(--set ai.enabled=true --set mcp.enabled=true --set allowDropMonitor.enabled=true --set kafka.enableUI=true)
KERBEROS=(--set kerberos.enabled=true --set kerberos.keytabSecret=axera-kerberos --set kerberos.realm=TEST.INVALID)
OFF=(--set podSecurity.readOnlyRootFilesystem=false --set podSecurity.seccompProfile=none)
REMOTE=(--set kafka.remoteAccess.enabled=true --set kafka.remoteAccess.advertisedHost=192.0.2.10 --set 'kafka.remoteAccess.users={cluster-a}')

# Fill a profile's "<<< FILL" placeholders, each with a value of its type.
fill() {
  python3 -I - "$1" "$2" <<'PY'
import re, sys
src, dst = sys.argv[1], sys.argv[2]
by_key = {
    "host": '"axera.test.invalid"',
    "gateway": '"istio-system/axera-gateway"',
    "tls": "false",
    "className": '"nginx"',
    "storageClass": '"standard"',
    "appDbConnString": '"Host=pg.test.invalid;Port=5432;Database=MicrosegmentationDB;Username=axera;Password=test;SslMode=Require"',
    "radarConnString": '"Host=pg.test.invalid;Port=5432;Database=AxeraRadarDB;Username=axera;Password=test;SslMode=Require"',
    "bootstrapServers": '"kafka.test.invalid:9093"',
    "saslUsername": '"axera"',
    "saslPassword": '"test"',
}
out = []
for line in open(src, encoding="utf-8"):
    m = re.match(r'^(\s*)([A-Za-z0-9_]+):\s*"?<<< FILL[^\n]*$', line.rstrip("\n"))
    if m:
        if m.group(2) not in by_key:
            sys.exit(f"{src}: no test value for the placeholder of {m.group(2)}")
        line = f"{m.group(1)}{m.group(2)}: {by_key[m.group(2)]}\n"
    out.append(line)
text = "".join(out)
if "<<< FILL" in text:
    sys.exit(f"{src}: a placeholder is left")
open(dst, "w", encoding="utf-8").write(text)
PY
}

CASES="$WORK/cases"
: > "$CASES"
# case <name> <args...>: one render input, the same for this chart and, with --against, the archive.
case_() {
  local name=$1; shift
  printf '%s' "$name" >> "$CASES"
  printf '\t%s' "$@" >> "$CASES"
  printf '\n' >> "$CASES"
}

for d in openshift k3s rke2 anthos vanilla; do
  extra=("${FIXED[@]}")
  [ "$d" = anthos ] && extra+=("${ANTHOS[@]}")
  case_ "$d" --set "global.distribution=$d" "${extra[@]}"
  case_ "$d-optional" --set "global.distribution=$d" "${extra[@]}" "${OPTIONAL[@]}"
  case_ "$d-optional-kerberos" --set "global.distribution=$d" "${extra[@]}" "${OPTIONAL[@]}" "${KERBEROS[@]}"
  # Remote access to the in-cluster Kafka (its init step, start wrapper and users sidecar). Not in the base archive.
  if [ -z "$AGAINST" ]; then
    case_ "$d-kafka-remote-saslssl" --set "global.distribution=$d" "${extra[@]}" "${OPTIONAL[@]}" "${REMOTE[@]}"
    case_ "$d-kafka-remote-plaintext" --set "global.distribution=$d" "${extra[@]}" "${OPTIONAL[@]}" "${REMOTE[@]}" \
      --set kafka.remoteAccess.securityProtocol=Plaintext
  fi
done
for f in "$CHART"/profiles/*.yaml "$CHART"/examples/*.yaml; do
  base=$(basename "$f" .yaml)
  fill "$f" "$WORK/values/$base.yaml"
  case "$base" in
    values-external-data|values-central-external)
      # Overlays: on top of the defaults with the fixed values, never alone.
      case_ "$base" "${FIXED[@]}" -f "$WORK/values/$base.yaml" ;;
    *)
      case_ "$base" -f "$WORK/values/$base.yaml" ;;
  esac
done

# render <chart> <out> <args...>: one helm template, as one JSON document per line.
render() {
  local chart=$1 out=$2; shift 2
  if ! helm template axera "$chart" -n axera-central "$@" > "$out.yaml" 2> "$out.err"; then
    echo "FAIL render $(basename "$out"): $(tail -3 "$out.err")" >&2
    return 1
  fi
  yq eval-all -o=json -I=0 '.' "$out.yaml" > "$out.jsonl"
}

status=0
ARCHIVE_CHART=""
if [ -n "$AGAINST" ]; then
  mkdir -p "$WORK/archive"
  tar -xzf "$AGAINST" -C "$WORK/archive"
  ARCHIVE_CHART="$WORK/archive/axera"
  # The shipped SQL moves with every release (its text, the newest-migration ids the pods wait for and the
  # migrate Jobs' hashed names), so this chart is rendered from a scratch copy that carries the archive's SQL.
  # The comparison is about everything else.
  mkdir -p "$WORK/chart"
  cp -R "$CHART" "$WORK/chart/axera"
  cp "$ARCHIVE_CHART"/sql/*.sql "$WORK/chart/axera/sql/"
  CHART="$WORK/chart/axera"
fi

while IFS=$'\t' read -r -a row; do
  name=${row[0]}
  args=("${row[@]:1}")
  if [ -n "$AGAINST" ]; then
    render "$CHART" "$WORK/out/$name.off" "${args[@]}" "${OFF[@]}" || status=1
    render "$ARCHIVE_CHART" "$WORK/out/$name.archive" "${args[@]}" || status=1
  else
    render "$CHART" "$WORK/out/$name.on" "${args[@]}" || status=1
    render "$CHART" "$WORK/out/$name.off" "${args[@]}" "${OFF[@]}" || status=1
  fi
done < "$CASES"

WRITABLE_ROOT="$WRITABLE_ROOT" python3 -I - "$WORK/out" "$CASES" "${AGAINST:+against}" <<'PY' || status=1
import json, os, sys
out, cases, mode = sys.argv[1], sys.argv[2], (sys.argv[3] if len(sys.argv) > 3 else "check")
writable = [tuple(l.split()[:2]) for l in os.environ["WRITABLE_ROOT"].strip().splitlines() if l.strip()]
def is_writable(key, image):
    return any(k == key and (m == "*" or m in image) for k, m in writable)

def docs(path):
    if not os.path.exists(path):
        return None
    return [d for d in (json.loads(l) for l in open(path) if l.strip()) if isinstance(d, dict)]

def pods(ds):
    for d in ds:
        k, spec = d.get("kind"), d.get("spec") or {}
        if k == "Pod":
            yield d, spec
        elif k in ("Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "Job"):
            yield d, (spec.get("template") or {}).get("spec") or {}
        elif k == "CronJob":
            yield d, ((((spec.get("jobTemplate") or {}).get("spec") or {}).get("template") or {}).get("spec")) or {}

def containers(spec):
    return (spec.get("initContainers") or []) + (spec.get("containers") or [])

failures, summary = [], []
names = [l.split("\t")[0] for l in open(cases) if l.strip()]

if mode == "against":
    def norm(ds):
        keep = []
        for d in ds:
            if d.get("kind") == "Secret":
                continue
            for lbls in walk_labels(d):
                if "helm.sh/chart" in lbls:
                    lbls["helm.sh/chart"] = "axera"
            keep.append(d)
        return sorted(json.dumps(d, sort_keys=True) for d in keep)
    def walk_labels(o):
        if isinstance(o, dict):
            for k, v in o.items():
                if k == "labels" and isinstance(v, dict):
                    yield v
                else:
                    yield from walk_labels(v)
        elif isinstance(o, list):
            for v in o:
                yield from walk_labels(v)
    for n in names:
        a, b = docs(f"{out}/{n}.off.jsonl"), docs(f"{out}/{n}.archive.jsonl")
        if a is None or b is None:
            failures.append(f"{n}: not rendered"); continue
        na, nb = norm(a), norm(b)
        if na == nb:
            summary.append(f"same  {n}: {len(na)} objects (Secrets aside)")
        else:
            only_a = [x for x in na if x not in nb]
            only_b = [x for x in nb if x not in na]
            failures.append(f"{n}: differs from the archive: {len(only_a)} objects only here, {len(only_b)} only there")
            for x in only_a[:3]:
                o = json.loads(x); failures.append(f"    here:  {o.get('kind')}/{o.get('metadata',{}).get('name')}")
            for x in only_b[:3]:
                o = json.loads(x); failures.append(f"    there: {o.get('kind')}/{o.get('metadata',{}).get('name')}")
else:
    for n in names:
        for state in ("on", "off"):
            ds = docs(f"{out}/{n}.{state}.jsonl")
            if ds is None:
                failures.append(f"{n} ({state}): not rendered"); continue
            sccs = [d for d in ds if d.get("kind") == "SecurityContextConstraints"]
            # OpenShift renders Routes or the SCC; no other distribution renders either.
            openshift = any(d.get("apiVersion", "").startswith(("route.openshift.io", "security.openshift.io")) for d in ds)
            npods = ncont = 0
            for d, spec in pods(ds):
                npods += 1
                wl = d.get("metadata", {}).get("name", "?")
                where = f"{n} ({state}): {d.get('kind')}/{wl}"
                prof = ((spec.get("securityContext") or {}).get("seccompProfile") or {}).get("type")
                if state == "on" and not openshift and prof != "RuntimeDefault":
                    failures.append(f"{where}: the pod does not ask for RuntimeDefault")
                if (state == "off" or openshift) and prof is not None:
                    failures.append(f"{where}: the pod sets a pod-level seccompProfile ({prof})")
                # Every mount names a volume of its pod (or a claim template), and no volume name repeats.
                vnames = [v.get("name") for v in spec.get("volumes") or []]
                if len(vnames) != len(set(vnames)):
                    failures.append(f"{where}: a volume name repeats: {vnames}")
                claims = [t.get("metadata", {}).get("name") for t in (d.get("spec") or {}).get("volumeClaimTemplates") or []]
                for c in containers(spec):
                    for m in c.get("volumeMounts") or []:
                        if m.get("name") not in vnames + claims:
                            failures.append(f"{where}: container {c.get('name')} mounts {m.get('name')}, which the pod does not define")
                    mpaths = [m.get("mountPath") for m in c.get("volumeMounts") or []]
                    if len(mpaths) != len(set(mpaths)):
                        failures.append(f"{where}: container {c.get('name')} mounts a path twice: {mpaths}")
                for c in containers(spec):
                    ncont += 1
                    ro = (c.get("securityContext") or {}).get("readOnlyRootFilesystem")
                    key = f"{wl}/{c.get('name')}"
                    exempt = is_writable(key, c.get("image", ""))
                    if state == "on" and not exempt and ro is not True:
                        failures.append(f"{where}: container {c.get('name')} has no read-only root")
                    if state == "on" and exempt and ro is True:
                        failures.append(f"{where}: container {c.get('name')} is listed as writable but is read-only")
                    if state == "off" and ro is True:
                        failures.append(f"{where}: container {c.get('name')} is read-only with the switch off")
            for s in sccs:
                profiles = s.get("seccompProfiles")
                if state == "on" and profiles != ["runtime/default"]:
                    failures.append(f"{n} ({state}): SCC {s['metadata']['name']} lists {profiles}, not [runtime/default]")
                if state == "off" and profiles:
                    failures.append(f"{n} ({state}): SCC {s['metadata']['name']} lists seccompProfiles with the switch off")
            summary.append(f"{state:3}  {n}: {npods} pods, {ncont} containers, SCC {'yes' if sccs else 'no'}, {'OpenShift' if openshift else 'not OpenShift'}")

print("\n".join(summary))
if failures:
    print(f"\n{len(failures)} failures:")
    print("\n".join(failures))
    sys.exit(1)
print(f"\nOK: {len(names)} inputs" + (" equal the archive" if mode == "against" else ", switches on and off"))
print("Writable roots: " + (", ".join(f"{k} ({m})" for k, m in writable) or "none"))
PY
exit $status
