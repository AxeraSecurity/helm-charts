{{- /*
  PR 11 part 4: remote access to the bundled Kafka for agents on other clusters.

  Define-only, and byte-identical in the operator's chart and the public chart: a test in each repository pins its
  sha256. It calls no helper of either chart; whatever differs between them is passed in as an argument.

  The first rule: nothing here may stop the platform's own Kafka. Its Secret volumes are optional, its init step
  never fails, the start wrapper drops the remote listener when a TLS mode has no key store, and the users sidecar
  never exits.
*/}}

{{- /* kafkaRemote.values: kafka.remoteAccess with its defaults filled in, as JSON. An absent block is off. */}}
{{- define "kafkaRemote.values" -}}
{{- $d := dict "enabled" false "serviceType" "NodePort" "advertisedHost" "" "nodePort" 30094 "port" 9094 "serviceAnnotations" (dict) "loadBalancerSourceRanges" (list) "securityProtocol" "SaslSsl" "users" (list) "tls" (dict "secretName" "") -}}
{{- $v := (.Values.kafka | default dict).remoteAccess | default dict -}}
{{- $r := mergeOverwrite $d (deepCopy $v) -}}
{{- if not $r.users }}{{ $_ := set $r "users" (list) }}{{ end -}}
{{- if not $r.serviceAnnotations }}{{ $_ := set $r "serviceAnnotations" (dict) }}{{ end -}}
{{- if not $r.loadBalancerSourceRanges }}{{ $_ := set $r "loadBalancerSourceRanges" (list) }}{{ end -}}
{{- if not $r.tls }}{{ $_ := set $r "tls" (dict "secretName" "") }}{{ end -}}
{{- toJson $r -}}
{{- end -}}

{{- /* kafkaRemote.on: "true" when remote access is enabled on a bundled (not external) Kafka. */}}
{{- define "kafkaRemote.on" -}}
{{- $r := include "kafkaRemote.values" . | fromJson -}}
{{- if and $r.enabled (not (.Values.kafka | default dict).external) -}}true{{- end -}}
{{- end -}}

{{- /* kafkaRemote.sasl and kafkaRemote.tls: the listener logs in (SCRAM) / encrypts. */}}
{{- define "kafkaRemote.sasl" -}}
{{- $r := include "kafkaRemote.values" . | fromJson -}}
{{- if has $r.securityProtocol (list "SaslPlaintext" "SaslSsl") -}}true{{- end -}}
{{- end -}}
{{- define "kafkaRemote.tls" -}}
{{- $r := include "kafkaRemote.values" . | fromJson -}}
{{- if has $r.securityProtocol (list "Ssl" "SaslSsl") -}}true{{- end -}}
{{- end -}}

{{- /*
  kafkaRemote.validate: the CRD's rules, for the public chart (the operator's API server applies them first). Renders
  nothing; fails with the same words.
*/}}
{{- define "kafkaRemote.validate" -}}
{{- $r := include "kafkaRemote.values" . | fromJson -}}
{{- if $r.enabled -}}
{{- if (.Values.kafka | default dict).external -}}
{{- fail "kafka.remoteAccess opens the bundled Kafka to other clusters: it can't be enabled with kafka.external" -}}
{{- end -}}
{{- if not $r.advertisedHost -}}
{{- fail "kafka.remoteAccess.enabled needs advertisedHost: the address the remote agents dial" -}}
{{- end -}}
{{- if or (gt (len $r.advertisedHost) 253) (not (regexMatch "^([A-Za-z0-9]([-A-Za-z0-9]{0,61}[A-Za-z0-9])?)(\\.[A-Za-z0-9]([-A-Za-z0-9]{0,61}[A-Za-z0-9])?)*$" $r.advertisedHost)) -}}
{{- fail (printf "kafka.remoteAccess.advertisedHost %q: a DNS name or an IPv4 address, with no scheme, port or path" $r.advertisedHost) -}}
{{- end -}}
{{- if not (has $r.serviceType (list "NodePort" "LoadBalancer")) -}}
{{- fail (printf "kafka.remoteAccess.serviceType %q: NodePort or LoadBalancer" (toString $r.serviceType)) -}}
{{- end -}}
{{- if not (has $r.securityProtocol (list "Plaintext" "Ssl" "SaslPlaintext" "SaslSsl")) -}}
{{- fail (printf "kafka.remoteAccess.securityProtocol %q: Plaintext, Ssl, SaslPlaintext or SaslSsl" (toString $r.securityProtocol)) -}}
{{- end -}}
{{- if or (lt (int $r.nodePort) 30000) (gt (int $r.nodePort) 32767) -}}
{{- fail (printf "kafka.remoteAccess.nodePort %v: 30000 to 32767" $r.nodePort) -}}
{{- end -}}
{{- if or (lt (int $r.port) 1) (gt (int $r.port) 65535) -}}
{{- fail (printf "kafka.remoteAccess.port %v: 1 to 65535" $r.port) -}}
{{- end -}}
{{- if and (include "kafkaRemote.sasl" .) (not $r.users) -}}
{{- fail "kafka.remoteAccess with SaslPlaintext or SaslSsl needs users: one per remote cluster" -}}
{{- end -}}
{{- end -}}
{{- if gt (len $r.users) 64 -}}
{{- fail (printf "kafka.remoteAccess.users: at most 64 (got %d)" (len $r.users)) -}}
{{- end -}}
{{- range $u := $r.users -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$" (toString $u)) -}}
{{- fail (printf "kafka.remoteAccess.users %q: a DNS label (lower-case letters, digits and -, at most 63)" (toString $u)) -}}
{{- end -}}
{{- end -}}
{{- if ne (len $r.users) (len (uniq $r.users)) -}}
{{- fail "kafka.remoteAccess.users: each name once" -}}
{{- end -}}
{{- end -}}

{{- /*
  KF3, the listener. The name stays REMOTE, with no SSL or SASL_ in it: the image's configure script refuses to start
  when an advertised listener's name contains them and its own SSL or SASL variables are unset. The probes, Radar,
  the API and the local agents keep using PLAINTEXT on 9092.
*/}}
{{- define "kafkaRemote.protocol" -}}
{{- $r := include "kafkaRemote.values" . | fromJson -}}
{{- get (dict "Plaintext" "PLAINTEXT" "Ssl" "SSL" "SaslPlaintext" "SASL_PLAINTEXT" "SaslSsl" "SASL_SSL") $r.securityProtocol -}}
{{- end -}}

{{- /* kafkaRemote.advertisedPort: the port the remote agents dial, the NodePort's or the load balancer's. */}}
{{- define "kafkaRemote.advertisedPort" -}}
{{- $r := include "kafkaRemote.values" . | fromJson -}}
{{- if eq $r.serviceType "LoadBalancer" }}{{ int $r.port }}{{ else }}{{ int $r.nodePort }}{{ end -}}
{{- end -}}

{{- /* The suffixes of KAFKA_LISTENERS, KAFKA_ADVERTISED_LISTENERS and KAFKA_LISTENER_SECURITY_PROTOCOL_MAP; off, none. */}}
{{- define "kafkaRemote.listeners" -}}
{{- if include "kafkaRemote.on" . }},REMOTE://0.0.0.0:9094{{ end -}}
{{- end -}}
{{- define "kafkaRemote.advertised" -}}
{{- if include "kafkaRemote.on" . -}}
{{- $r := include "kafkaRemote.values" . | fromJson -}}
,REMOTE://{{ $r.advertisedHost }}:{{ include "kafkaRemote.advertisedPort" . }}
{{- end -}}
{{- end -}}
{{- define "kafkaRemote.protocolMap" -}}
{{- if include "kafkaRemote.on" . }},REMOTE:{{ include "kafkaRemote.protocol" . }}{{ end -}}
{{- end -}}

{{- /* kafkaRemote.env: the broker's further variables, as env list items; off, nothing. */}}
{{- define "kafkaRemote.env" -}}
{{- if include "kafkaRemote.on" . -}}
- { name: KAFKA_INTER_BROKER_LISTENER_NAME, value: "PLAINTEXT" }
{{- if include "kafkaRemote.tls" . }}
- { name: KAFKA_LISTENER_NAME_REMOTE_SSL_KEYSTORE_TYPE, value: "PEM" }
- { name: KAFKA_LISTENER_NAME_REMOTE_SSL_KEYSTORE_LOCATION, value: "/opt/kafka/config/remote-tls/keystore.pem" }
{{- end }}
{{- end -}}
{{- end -}}

{{- /* kafkaRemote.containerPort: the broker's port list item; off, nothing. */}}
{{- define "kafkaRemote.containerPort" -}}
{{- if include "kafkaRemote.on" . -}}
- { containerPort: 9094, name: remote }
{{- end -}}
{{- end -}}

{{- /*
  kafkaRemote.podToken: on, the Kafka pod gets no service-account token. Nothing in it calls the API, and the account
  may read every Secret of the namespace. Off, nothing (the base's render).
*/}}
{{- define "kafkaRemote.podToken" -}}
{{- if include "kafkaRemote.on" . -}}
automountServiceAccountToken: false
{{- end -}}
{{- end -}}

{{- /*
  kafkaRemote.service: Service kafka-remote, a document of its own starting with ---; off, nothing.
  Arguments: ctx (the chart's root context) and labels (the chart's rendered labels).
  externalTrafficPolicy Cluster: any node forwards, so the broker can move between nodes.
*/}}
{{- define "kafkaRemote.service" -}}
{{- $ctx := .ctx -}}
{{- if include "kafkaRemote.on" $ctx -}}
{{- $r := include "kafkaRemote.values" $ctx | fromJson }}
---
apiVersion: v1
kind: Service
metadata:
  name: kafka-remote
  namespace: {{ $ctx.Values.global.namespace }}
  labels: {{- .labels | nindent 4 }}
  {{- with $r.serviceAnnotations }}
  annotations: {{- toYaml . | nindent 4 }}
  {{- end }}
spec:
  type: {{ $r.serviceType }}
  externalTrafficPolicy: Cluster
  selector: { app: kafka }
  {{- if and (eq $r.serviceType "LoadBalancer") $r.loadBalancerSourceRanges }}
  loadBalancerSourceRanges: {{- toYaml $r.loadBalancerSourceRanges | nindent 4 }}
  {{- end }}
  ports:
    {{- if eq $r.serviceType "LoadBalancer" }}
    - { name: remote, port: {{ int $r.port }}, targetPort: 9094, protocol: TCP }
    {{- else }}
    - { name: remote, port: 9094, targetPort: 9094, nodePort: {{ int $r.nodePort }}, protocol: TCP }
    {{- end }}
{{- end -}}
{{- end -}}

{{- /*
  kafkaRemote.networkPolicy: NetworkPolicy allow-remote-agents-to-kafka, a document of its own starting with ---; off,
  nothing. The chart includes it where networkPolicies.enabled holds and kafka.external doesn't. Arguments: ctx,
  labels, and unrestricted (the public chart's networkPolicies.kafkaClients.unrestricted: there no policy selects
  Kafka, so all its ports are open, and one that selected it for 9094 would close 9092 to every client).
  From anywhere: NodePort traffic usually arrives NATed by the node, so a source rule would cut real agents.
*/}}
{{- define "kafkaRemote.networkPolicy" -}}
{{- $ctx := .ctx -}}
{{- if and (include "kafkaRemote.on" $ctx) (not .unrestricted) }}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-remote-agents-to-kafka
  namespace: {{ $ctx.Values.global.namespace }}
  labels: {{- .labels | nindent 4 }}
spec:
  podSelector:
    matchLabels: { app: kafka }
  ingress:
    - ports:
        - { protocol: TCP, port: 9094 }
  policyTypes: [Ingress]
{{- end -}}
{{- end -}}

{{- /*
  KF4, the certificate (Ssl and SaslSsl). kafkaRemote.createSecrets: "true" when the chart renders Secrets
  (secrets.create true and secrets.source Kubernetes), as each chart's 10-secrets.yaml decides for its own.
*/}}
{{- define "kafkaRemote.createSecrets" -}}
{{- $create := true -}}
{{- if and .Values.secrets (kindIs "bool" .Values.secrets.create) }}{{ $create = .Values.secrets.create }}{{ end -}}
{{- if include "axera.secretsFromFiles" . }}{{ $create = false }}{{ end -}}
{{- if $create }}true{{ end -}}
{{- end -}}

{{- /* kafkaRemote.tlsSecretName: the Secret the broker's key and certificate come from. */}}
{{- define "kafkaRemote.tlsSecretName" -}}
{{- $r := include "kafkaRemote.values" . | fromJson -}}
{{- $r.tls.secretName | default "kafka-remote-tls" -}}
{{- end -}}

{{- /*
  kafkaRemote.material: the generated Secrets' data (base64, as a Secret's data holds it) and the certificate's
  checksum, as JSON. Computed once per render and kept on the root context (never in .Values, which a template could
  print), so 10-secrets.yaml, 30-kafka.yaml and NOTES see the same certificate and passwords.
  - kafka-remote-ca: read back; generated once (genCA, 3650 days) when absent. Never issued again.
  - kafka-remote-tls: read back; issued from that CA (genSignedCert, 730 days, CN and SAN advertisedHost, an IP
    into ips, a name into dnsNames) when absent, when its san differs from advertisedHost, when its ca.crt is not
    the CA's, or with fewer than 30 days left.
  - With tls.secretName, or when the chart renders no Secrets: nothing generated; the checksum reads that Secret
    where lookup can.
*/}}
{{- define "kafkaRemote.material" -}}
{{- if not (hasKey . "_kafkaRemote") -}}
{{- $m := dict -}}
{{- if include "kafkaRemote.on" . -}}
{{- $r := include "kafkaRemote.values" . | fromJson -}}
{{- $ns := .Values.global.namespace -}}
{{- if include "kafkaRemote.tls" . -}}
{{- $tlsData := (lookup "v1" "Secret" $ns (include "kafkaRemote.tlsSecretName" .)).data | default dict -}}
{{- if and (not $r.tls.secretName) (include "kafkaRemote.createSecrets" .) -}}
{{- $caData := (lookup "v1" "Secret" $ns "kafka-remote-ca").data | default dict -}}
{{- $caCrt := index $caData "ca.crt" | default "" -}}
{{- $caKey := index $caData "ca.key" | default "" -}}
{{- if not (and $caCrt $caKey) -}}
{{- $gen := genCA "Axera Kafka remote access CA" 3650 -}}
{{- $caCrt = $gen.Cert | b64enc -}}
{{- $caKey = $gen.Key | b64enc -}}
{{- end -}}
{{- $_ := set $m "caCrt" $caCrt -}}
{{- $_ := set $m "caKey" $caKey -}}
{{- $host := $r.advertisedHost -}}
{{- $left := 0 -}}
{{- with index $tlsData "notAfter" -}}
{{- $left = sub (int64 (unixEpoch (toDate "2006-01-02T15:04:05Z07:00" (b64dec .)))) (int64 (unixEpoch now)) -}}
{{- end -}}
{{- $keep := and (index $tlsData "tls.crt") (index $tlsData "tls.key") (eq (index $tlsData "san" | default "" | b64dec) $host) (eq (index $tlsData "ca.crt" | default "") $caCrt) (gt (int64 $left) 2592000) -}}
{{- if $keep -}}
{{- range $k := list "tls.crt" "tls.key" "ca.crt" "san" "notAfter" }}{{ $_ := set $m (printf "tls:%s" $k) (index $tlsData $k) }}{{ end -}}
{{- else -}}
{{- $ca := buildCustomCert $caCrt $caKey -}}
{{- $ips := list -}}
{{- $dns := list -}}
{{- if regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$" $host }}{{ $ips = list $host }}{{ else }}{{ $dns = list $host }}{{ end -}}
{{- $cert := genSignedCert $host $ips $dns 730 $ca -}}
{{- $_ := set $m "tls:tls.crt" ($cert.Cert | b64enc) -}}
{{- $_ := set $m "tls:tls.key" ($cert.Key | b64enc) -}}
{{- $_ := set $m "tls:ca.crt" $caCrt -}}
{{- $_ := set $m "tls:san" ($host | b64enc) -}}
{{- $_ := set $m "tls:notAfter" (dateInZone "2006-01-02T15:04:05Z07:00" (now | dateModify "+17520h") "UTC" | b64enc) -}}
{{- end -}}
{{- $_ := set $m "tlsChecksum" (get $m "tls:tls.crt" | sha256sum) -}}
{{- else -}}
{{- $_ := set $m "tlsChecksum" (index $tlsData "tls.crt" | default "" | sha256sum) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $_ := set . "_kafkaRemote" $m -}}
{{- end -}}
{{- toJson (get . "_kafkaRemote") -}}
{{- end -}}

{{- /* kafkaRemote.podAnnotations: on with TLS, the certificate's checksum, so a new certificate restarts the broker. */}}
{{- define "kafkaRemote.podAnnotations" -}}
{{- if and (include "kafkaRemote.on" .) (include "kafkaRemote.tls" .) -}}
{{- $m := include "kafkaRemote.material" . | fromJson -}}
checksum/kafka-remote-tls: {{ $m.tlsChecksum | quote }}
{{- end -}}
{{- end -}}

{{- /*
  kafkaRemote.secrets: the generated Secrets, each a document of its own starting with ---, as data (a key dropped
  later leaves the stored object) with helm.sh/resource-policy: keep. Arguments: ctx and labels.
*/}}
{{- define "kafkaRemote.secrets" -}}
{{- $ctx := .ctx -}}
{{- if and (include "kafkaRemote.on" $ctx) (include "kafkaRemote.createSecrets" $ctx) -}}
{{- $m := include "kafkaRemote.material" $ctx | fromJson -}}
{{- $ns := $ctx.Values.global.namespace -}}
{{- if $m.caCrt }}
---
apiVersion: v1
kind: Secret
metadata:
  name: kafka-remote-ca
  namespace: {{ $ns }}
  labels: {{- .labels | nindent 4 }}
  annotations:
    helm.sh/resource-policy: keep
type: Opaque
data:
  ca.crt: {{ $m.caCrt }}
  ca.key: {{ $m.caKey }}
---
apiVersion: v1
kind: Secret
metadata:
  name: kafka-remote-tls
  namespace: {{ $ns }}
  labels: {{- .labels | nindent 4 }}
  annotations:
    helm.sh/resource-policy: keep
type: Opaque
data:
  {{- range $k := list "tls.crt" "tls.key" "ca.crt" "san" "notAfter" }}
  {{ $k }}: {{ get $m (printf "tls:%s" $k) }}
  {{- end }}
{{- end }}
{{- end -}}
{{- end -}}

{{- /*
  kafkaRemote.initScript: the copy-config init step's part for Ssl and SaslSsl, after the copy. Outside set -e, and
  the step exits 0: a missing Secret (its volume is optional) or a key that doesn't parse writes no keystore.pem,
  and the start wrapper then starts the broker without the remote listener. Kafka's PEM key store reads only
  unencrypted PKCS#8, so openssl pkey converts any key (PKCS#1, PKCS#8, SEC1). It logs one line, never the key.
*/}}
{{- define "kafkaRemote.initScript" -}}
{{- if and (include "kafkaRemote.on" .) (include "kafkaRemote.tls" .) -}}
set +e
umask 077
s=/etc/kafka-remote-tls d=/mnt/config/remote-tls n={{ include "kafkaRemote.tlsSecretName" . | quote }}
mkdir -p "$d"
if [ ! -s "$s/tls.key" ] || [ ! -s "$s/tls.crt" ]; then
  echo "kafka-remote: Secret $n has no tls.key or tls.crt: no key store, remote access is off for this start"
elif ! openssl pkey -in "$s/tls.key" -passin pass: -out "$d/key.pem" >/dev/null 2>&1; then
  echo "kafka-remote: Secret $n, key tls.key: not an unencrypted private key: no key store, remote access is off for this start"
else
  cat "$d/key.pem" "$s/tls.crt" > "$d/keystore.pem" && chmod 0600 "$d/keystore.pem"
fi
rm -f "$d/key.pem"
exit 0
{{- end -}}
{{- end -}}

{{- /* kafkaRemote.initMounts: the init step's read-only mount of the TLS Secret; off or without TLS, nothing. */}}
{{- define "kafkaRemote.initMounts" -}}
{{- if and (include "kafkaRemote.on" .) (include "kafkaRemote.tls" .) -}}
- { name: kafka-remote-tls, mountPath: /etc/kafka-remote-tls, readOnly: true }
{{- end -}}
{{- end -}}

{{- /* kafkaRemote.volumes: the pod's remote-access volumes, each Secret optional; off, nothing. */}}
{{- define "kafkaRemote.volumes" -}}
{{- if and (include "kafkaRemote.on" .) (include "kafkaRemote.tls" .) -}}
- name: kafka-remote-tls
  secret: { secretName: {{ include "kafkaRemote.tlsSecretName" . }}, optional: true }
{{- end -}}
{{- end -}}

{{- /*
  kafkaRemote.args: the kafka container's args with Ssl and SaslSsl (args, not command, so the image's entrypoint
  still runs). Without a key store it starts the broker without the remote listener: the REMOTE entries leave the
  three listener variables and every KAFKA_LISTENER_NAME_REMOTE_* variable is unset, with one log line. Then the
  image's own start. Off or without TLS, nothing (the image's command runs as before).
*/}}
{{- define "kafkaRemote.args" -}}
{{- if and (include "kafkaRemote.on" .) (include "kafkaRemote.tls" .) -}}
args:
  - bash
  - -c
  - |
    if [ ! -s /opt/kafka/config/remote-tls/keystore.pem ]; then
      drop() {
        local out="" e
        IFS=, read -ra parts <<<"$1"
        for e in "${parts[@]}"; do [[ $e == REMOTE:* ]] || out+="${out:+,}$e"; done
        printf '%s' "$out"
      }
      export KAFKA_LISTENERS="$(drop "$KAFKA_LISTENERS")"
      export KAFKA_ADVERTISED_LISTENERS="$(drop "$KAFKA_ADVERTISED_LISTENERS")"
      export KAFKA_LISTENER_SECURITY_PROTOCOL_MAP="$(drop "$KAFKA_LISTENER_SECURITY_PROTOCOL_MAP")"
      for v in $(compgen -e); do [[ $v == KAFKA_LISTENER_NAME_REMOTE_* ]] && unset "$v"; done
      echo "kafka-remote: no key store (see the copy-config log): remote access is off for this start"
    fi
    exec /etc/kafka/docker/run
{{- end -}}
{{- end -}}
