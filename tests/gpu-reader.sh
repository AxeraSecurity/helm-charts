#!/usr/bin/env bash
# Render checks of the axera-force chart's GPU reader (gpu.*, templates/70-gpu-reader.yaml).
#
#   tests/gpu-reader.sh
#
# Off by default: nothing of it is rendered. Asked for with no image or no namespace known: refused, with the reason in
# the render's own error, since helm template (GitOps) prints no notes. On: a ServiceAccount, a Role
# and a RoleBinding in the GPU Operator's namespace (pods get/list/watch, nothing cluster-wide) and one Deployment, on
# every distribution, and nothing else of the chart changes. The pod's labels are the ones that the axera chart's
# Kafka policy admits. How it logs in to Kafka follows the agent, Kerberos included.
# Needs helm 3 and yq v4 (github.com/mikefarah/yq). Renders only (helm template): no cluster is contacted, so the
# lookup of the GPU Operator's ClusterPolicy is not covered here.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHART="$ROOT/charts/axera-force"
PLATFORM="$ROOT/charts/axera"
for tool in helm yq; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
done
export KUBECONFIG=/dev/null
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

fail=0
err() { echo "FAIL: $*" >&2; fail=1; }
IMAGE=registry.example.com/axera/gpu-reader:test
ON=(--set "images.gpuReader=$IMAGE" --set gpu.enabled=true --set gpu.namespace=nvidia-gpu-operator)

render() { local ci=$1; shift; helm template t "$CHART" -n axera -f "$ci" "$@" 2>/dev/null; }
gpu() { yq -N 'select(.metadata.name | test("^axera-gpu-reader"))'; }
rest() { yq -N 'select(.metadata.name | test("^axera-gpu-reader") | not)'; }
pod() { yq -N 'select(.kind=="Deployment" and .metadata.name=="axera-gpu-reader") | .spec.template'; }
env_of() { yq -N -r "select(.kind==\"Deployment\" and .metadata.name==\"axera-gpu-reader\") | .spec.template.spec.containers[] | select(.name==\"reader\") | .env[] | select(.name==\"$1\") | .value // \"from \" + .valueFrom.secretKeyRef.name + \"/\" + .valueFrom.secretKeyRef.key"; }
is() { [ "$2" = "$3" ] || err "$1: got '$2', want '$3'"; }
# The message helm prints for a refused render, or "" when it renders.
refused() { local ci=$1; shift; helm template t "$CHART" -n axera -f "$ci" "$@" 2>&1 >/dev/null | grep -v '^WARNING' || true; }

for ci in "$CHART"/ci/*-values.yaml; do
  name=$(basename "$ci" -values.yaml)
  render "$ci" --set images.gpuReader= > "$T/off"
  [ -s "$T/off" ] || { err "$name: the chart without a reader does not render"; continue; }
  is "$name: no image" "$(gpu < "$T/off")" ""
  grep -qF "gpu.enabled is true, but the GPU reader cannot be installed: no GPU reader image (images.gpuReader)" \
    <<< "$(refused "$ci" "${ON[@]}" --set images.gpuReader=)" || err "$name: asked for without an image, and not refused"
  # Opt-in: the namespace alone does not ask for the reader.
  is "$name: gpu.enabled left out" "$(render "$ci" --set "images.gpuReader=$IMAGE" --set gpu.namespace=nvidia-gpu-operator | gpu)" ""
  is "$name: gpu.enabled null" "$(render "$ci" "${ON[@]}" --set gpu.enabled=null | gpu)" ""
  is "$name: gpu.enabled false" "$(render "$ci" "${ON[@]}" --set gpu.enabled=false | gpu)" ""
  grep -qF "gpu.enabled is true, but the GPU reader cannot be installed: gpu.namespace is empty" \
    <<< "$(refused "$ci" --set "images.gpuReader=$IMAGE" --set gpu.enabled=true)" || err "$name: asked for with no namespace known, and not refused"

  render "$ci" "${ON[@]}" > "$T/on"
  is "$name: objects" "$(yq -N -r 'select(.metadata.name | test("^axera-gpu-reader")) | .kind + " " + .metadata.namespace + "/" + .metadata.name' "$T/on")" \
"ServiceAccount axera/axera-gpu-reader
Role nvidia-gpu-operator/axera-gpu-reader-axera
RoleBinding nvidia-gpu-operator/axera-gpu-reader-axera
Deployment axera/axera-gpu-reader"
  is "$name: rest of the chart" "$(rest < "$T/on" | shasum)" "$(rest < "$T/off" | shasum)"
  is "$name: rights" "$(yq -N -o=json -I=0 'select(.kind=="Role" and .metadata.name=="axera-gpu-reader-axera") | .rules' "$T/on")" \
    '[{"apiGroups":[""],"resources":["pods"],"verbs":["get","list","watch"]}]'
  is "$name: who holds them" "$(yq -N 'select(.kind=="RoleBinding" and .metadata.name=="axera-gpu-reader-axera")' "$T/on" | yq -o=json -I=0 '[.roleRef.kind, .roleRef.name, .subjects]')" \
    '["Role","axera-gpu-reader-axera",[{"kind":"ServiceAccount","name":"axera-gpu-reader","namespace":"axera"}]]'
  is "$name: image" "$(pod < "$T/on" | yq -r '.spec.containers[].image')" "$IMAGE"
  is "$name: its own network" "$(pod < "$T/on" | yq -r '[.spec.hostNetwork, .spec.hostPID] | join(",")')" ","
  # What the restricted Pod Security level asks of every container.
  is "$name: security context" "$(pod < "$T/on" | yq -o=json -I=0 '[.spec.securityContext.runAsNonRoot, .spec.securityContext.seccompProfile.type, (.spec.containers[] | [.securityContext.allowPrivilegeEscalation, .securityContext.readOnlyRootFilesystem, .securityContext.capabilities.drop[0]])]')" \
    '[true,"RuntimeDefault",[false,true,"ALL"]]'
  cluster=$(yq -r .clusterName "$ci")
  is "$name: topic" "$(env_of KAFKA_TOPIC < "$T/on")" "$cluster-gpu"
  is "$name: cluster" "$(env_of AXERA_CLUSTER_NAME < "$T/on")" "$cluster"
  is "$name: exporters' namespace" "$(env_of GPU_OPERATOR_NAMESPACE < "$T/on")" nvidia-gpu-operator
done

CI="$CHART/ci/vanilla-values.yaml"
OCP="$CHART/ci/openshift-values.yaml"

# The Kafka policy of the platform chart on the same cluster admits this pod and nothing else of its namespace.
helm template p "$PLATFORM" -n axera-central --set expose.frontend.host=axera.example.test \
  --set 'networkPolicies.kafkaClients.gpuReaderNamespaces={axera}' 2>/dev/null \
  | yq -N -o=json -I=0 'select(.kind=="NetworkPolicy" and .metadata.name=="allow-agents-to-kafka") | .spec.ingress[].from[] | select(.podSelector != null and .namespaceSelector.matchExpressions[0].values[0] == "axera") | .podSelector.matchLabels' > "$T/admits"
is "the policy's labels" "$(cat "$T/admits")" '{"app.kubernetes.io/name":"axera","app.kubernetes.io/component":"gpu-reader"}'
is "the pod's labels" "$(render "$CI" "${ON[@]}" | pod | yq -o=json -I=0 '.metadata.labels | pick(["app.kubernetes.io/name","app.kubernetes.io/component"])')" "$(cat "$T/admits")"

# Kafka: as the agent logs in.
kafka() { # <case> <want: protocol|mechanism|user|password|CA file|skip|CA mounted> <values…>
  local c=$1 want=$2; shift 2
  render "$CI" "${ON[@]}" "$@" > "$T/k" || { err "$c: no render"; return; }
  is "$c" "$(env_of KAFKA_SECURITY_PROTOCOL < "$T/k")|$(env_of KAFKA_SASL_MECHANISM < "$T/k")|$(env_of KAFKA_SASL_USERNAME < "$T/k")|$(env_of KAFKA_SASL_PASSWORD < "$T/k")|$(env_of KAFKA_CA_FILE < "$T/k")|$(env_of KAFKA_INSECURE_SKIP_VERIFY < "$T/k")|$(pod < "$T/k" | yq -r '[.spec.volumes[] | select(.name=="kafka-certs") | .secret.secretName] | join(",")')" "$want"
}
kafka "Plaintext" "Plaintext||||||" --set kafka.securityProtocol=Plaintext
kafka "Ssl" "Ssl||||/etc/kafka-certs/ca.crt||kafka-ca" --set kafka.securityProtocol=Ssl
kafka "SaslPlaintext" "SaslPlaintext|Plain|from kafka-sasl/username|from kafka-sasl/password|||" --set kafka.securityProtocol=SaslPlaintext --set kafka.saslMechanism=Plain
kafka "SaslSsl" "SaslSsl|ScramSha512|from kafka-sasl/username|from kafka-sasl/password|/etc/kafka-certs/ca.crt||kafka-ca" --set kafka.securityProtocol=SaslSsl
kafka "public CA" "SaslSsl|ScramSha512|from kafka-sasl/username|from kafka-sasl/password|||" --set kafka.systemTrustStore=true
kafka "no verification" "SaslSsl|ScramSha512|from kafka-sasl/username|from kafka-sasl/password||true|" --set kafka.insecureSkipVerify=true

# Kerberos: through a shipper beside it, with the agent's keytab; nothing of the login in the reader itself.
KRB=(--set kafka.saslMechanism=Gssapi --set kafka.kerberos.principal=axera-agent@EXAMPLE.COM
  --set kafka.kerberos.keytabSecret=kafka-keytab --set-string "kafka.kerberos.krb5Conf=[libdefaults]")
render "$CI" "${ON[@]}" "${KRB[@]}" > "$T/krb" || err "Kerberos: no render"
is "Kerberos: containers" "$(pod < "$T/krb" | yq -r '[.spec.containers[].name] | join(",")')" "reader,shipper"
is "Kerberos: the shipper's image" "$(pod < "$T/krb" | yq -r '.spec.containers[1].image')" "$(yq -r .shipperKerberos.image "$CHART/values.yaml")"
is "Kerberos: the reader's login" "$(env_of KAFKA_BOOTSTRAP_SERVERS < "$T/krb")$(env_of KAFKA_SASL_MECHANISM < "$T/krb")$(env_of KAFKA_CA_FILE < "$T/krb")" ""
port=$(yq -N -r 'select(.kind=="ConfigMap" and .metadata.name=="axera-gpu-reader-relay") | .data["fluent-bit.conf"]' "$T/krb" | awk '$1=="Port"{print $2}')
is "Kerberos: the relay's address" "$(env_of GPU_RELAY_URL < "$T/krb")" "http://127.0.0.1:$port/v1/logs"
conf=$(yq -N -r 'select(.kind=="ConfigMap" and .metadata.name=="axera-gpu-reader-relay") | .data["fluent-bit.conf"]' "$T/krb")
for line in "Listen 127.0.0.1" "Topics $(yq -r .clusterName "$CI")-gpu" "Format raw" "rdkafka.security.protocol sasl_ssl" \
  "rdkafka.sasl.mechanisms GSSAPI" "rdkafka.sasl.kerberos.principal axera-agent@EXAMPLE.COM" "rdkafka.ssl.ca.location /etc/kafka-certs/ca.crt"; do
  echo "$conf" | awk '{$1=$1};1' | grep -qxF "$line" || err "Kerberos: the relay's configuration lacks '$line'"
done
is "Kerberos: user off OpenShift" "$(pod < "$T/krb" | yq -r '.spec.securityContext | [.runAsUser, .fsGroup] | join(",")')" "65532,65532"
is "Kerberos: user on OpenShift" "$(render "$OCP" "${ON[@]}" "${KRB[@]}" | pod | yq -r '.spec.securityContext | [.runAsUser, .fsGroup] | join(",")')" ","
sums() { render "$CI" "${ON[@]}" "${KRB[@]}" "$@" | pod | yq -r '.metadata.annotations | to_entries | map(.value) | join(",")'; }
[ "$(sums)" != "$(sums --set kafka.bootstrapServers=other.example.com:9093)" ] || err "Kerberos: a new broker address does not roll the pod"
[ "$(sums)" != "$(sums --set-string kafka.kerberos.keytabVersion=2)" ] || err "Kerberos: a rotated keytab does not roll the pod"
secret() { render "$CI" "${ON[@]}" --set kafka.createSecret=true --set kafka.saslUsername=u --set kafka.saslPassword="$1" --set kafka.caCert=x | pod | yq -r '.metadata.annotations["checksum/kafka-secret"]'; }
[ "$(secret one)" != "$(secret two)" ] || err "a new password does not roll the pod"

# The exporters over HTTPS.
render "$CI" "${ON[@]}" --set gpu.exporter.scheme=https --set gpu.exporter.port=9443 --set gpu.exporter.caConfigMap=dcgm-ca --set gpu.intervalSeconds=60 > "$T/x"
is "HTTPS with a CA" "$(env_of GPU_EXPORTER_SCHEME < "$T/x")|$(env_of GPU_EXPORTER_PORT < "$T/x")|$(env_of GPU_EXPORTER_CA_FILE < "$T/x")|$(env_of GPU_EXPORTER_SKIP_TLS < "$T/x")|$(pod < "$T/x" | yq -r '[.spec.volumes[] | select(.name=="gpu-exporter-ca") | .configMap.name] | join(",")')" \
  "https|9443|/etc/axera/gpu-exporter-ca/ca.crt||dcgm-ca"
is "the interval" "$(env_of GPU_INTERVAL_SECONDS < "$T/x")|$(pod < "$T/x" | yq -r '.spec.containers[0].livenessProbe | [.initialDelaySeconds, .periodSeconds] | join(",")')" "60|180,60"
render "$CI" "${ON[@]}" --set gpu.exporter.scheme=https --set gpu.exporter.skipTLS=true > "$T/x"
is "HTTPS without a check" "$(env_of GPU_EXPORTER_CA_FILE < "$T/x")|$(env_of GPU_EXPORTER_SKIP_TLS < "$T/x")" "|true"

# Placement: the agent's nodeSelector and affinity; its tolerations only when they are set.
render "$CI" "${ON[@]}" --set nodeSelector.pool=infra --set 'imagePullSecrets={mirror}' \
  --set-json 'affinity={"nodeAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":{"nodeSelectorTerms":[{"matchExpressions":[{"key":"type","operator":"NotIn","values":["virtual-kubelet"]}]}]}}}' > "$T/p"
is "placement" "$(pod < "$T/p" | yq -o=json -I=0 '[.spec.nodeSelector, .spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchExpressions[0].key, .spec.tolerations, .spec.imagePullSecrets]')" \
  '[{"kubernetes.io/arch":"amd64","kubernetes.io/os":"linux","pool":"infra"},"type",null,[{"name":"mirror"}]]'
is "tolerations" "$(render "$CI" "${ON[@]}" --set-json 'tolerations=[{"key":"infra","operator":"Exists"}]' | pod | yq -o=json -I=0 .spec.tolerations)" '[{"key":"infra","operator":"Exists"}]'

# The install notes name the topic, the consumer group and the namespace read. helm template skips NOTES.txt, so a copy of
# the chart renders it as a ConfigMap's text.
cp -R "$CHART" "$T/notes"
{ printf '{{- define "notesCheck.body" -}}\n'; cat "$CHART/templates/NOTES.txt"; printf '\n{{- end -}}\n'; } > "$T/notes/templates/_notes-check.tpl"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: { name: notes-check }\ndata:\n  notes: |\n{{ include "notesCheck.body" . | indent 4 }}\n' \
  > "$T/notes/templates/notes-check.yaml"
notes() { helm template t "$T/notes" -n axera -f "$CI" --show-only templates/notes-check.yaml "$@" 2>/dev/null; }
notes "${ON[@]}" > "$T/n" || err "the notes do not render"
for line in "$(yq -r .clusterName "$CI")-gpu  (GPU readings" "axera-gpu (GPU readings)" "reads the DCGM exporters in namespace nvidia-gpu-operator every 30 seconds"; do
  grep -qF -- "$line" "$T/n" || err "the notes lack '$line'"
done
is "notes without a reader" "$(notes --set images.gpuReader= | grep -ci gpu || true)" 0
is "notes by default" "$(notes --set "images.gpuReader=$IMAGE" | grep -ci gpu || true)" 0
says() { local want=$1; shift; notes "$@" > "$T/n" || err "the notes do not render: $*"; grep -qF -- "$want" "$T/n" || err "the notes lack '$want': $*"; }
says "WARNING: gpu.namespace is set, but there is no GPU reader: gpu.enabled is not true" --set "images.gpuReader=$IMAGE" --set gpu.namespace=nvidia-gpu-operator

# Refused settings.
no() { local want=$1; shift; refused "$CI" "${ON[@]}" "$@" | grep -qF -- "$want" || err "not refused with '$want': $*"; }
no "gpu.exporter: set caConfigMap or skipTLS, not both" --set gpu.exporter.scheme=https --set gpu.exporter.caConfigMap=a --set gpu.exporter.skipTLS=true
no "give each lane its own topic" --set "flow.externalTopic=$(yq -r .clusterName "$CI")-gpu"
no "helm template and GitOps, which cannot look for it, always need it" --set gpu.namespace=
no "gpu" --set gpu.intervalSeconds=5
no "gpu" --set gpu.namespace=Not_A_Name
no "gpu" --set gpu.exporter.scheme=ftp
no "gpu" --set gpu.unknown=1

[ "$fail" = 0 ] && echo "ok: the GPU reader on every distribution, its rights, Kafka logins, Kerberos relay, placement and refusals"
exit $fail
