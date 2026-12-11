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
{{- $d := dict "enabled" false "serviceType" "NodePort" "advertisedHost" "" "nodePort" 30094 "port" 9094 "serviceAnnotations" (dict) "routeAnnotations" (dict) "loadBalancerSourceRanges" (list) "securityProtocol" "SaslSsl" "users" (list) "tls" (dict "secretName" "") -}}
{{- $v := (.Values.kafka | default dict).remoteAccess | default dict -}}
{{- $r := mergeOverwrite $d (deepCopy $v) -}}
{{- if not $r.users }}{{ $_ := set $r "users" (list) }}{{ end -}}
{{- if not $r.serviceAnnotations }}{{ $_ := set $r "serviceAnnotations" (dict) }}{{ end -}}
{{- if not $r.routeAnnotations }}{{ $_ := set $r "routeAnnotations" (dict) }}{{ end -}}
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
{{- if not (has $r.serviceType (list "NodePort" "LoadBalancer" "Route")) -}}
{{- fail (printf "kafka.remoteAccess.serviceType %q: NodePort, LoadBalancer or Route" (toString $r.serviceType)) -}}
{{- end -}}
{{- if not (has $r.securityProtocol (list "Plaintext" "Ssl" "SaslPlaintext" "SaslSsl")) -}}
{{- fail (printf "kafka.remoteAccess.securityProtocol %q: Plaintext, Ssl, SaslPlaintext or SaslSsl" (toString $r.securityProtocol)) -}}
{{- end -}}
{{- if eq $r.serviceType "Route" -}}
{{- if not (has $r.securityProtocol (list "Ssl" "SaslSsl")) -}}
{{- fail "kafka.remoteAccess.serviceType Route needs securityProtocol Ssl or SaslSsl: the router picks the Route by the TLS server name" -}}
{{- end -}}
{{- if or (ne $r.advertisedHost (lower $r.advertisedHost)) (regexMatch "^[0-9]+[.][0-9]+[.][0-9]+[.][0-9]+$" $r.advertisedHost) -}}
{{- fail "kafka.remoteAccess.serviceType Route needs advertisedHost as a lower-case DNS name, not an IPv4 address: it becomes the Route's host" -}}
{{- end -}}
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

{{- /* kafkaRemote.advertisedPort: the port the remote agents dial, the NodePort's, the load balancer's or the router's (443). */}}
{{- define "kafkaRemote.advertisedPort" -}}
{{- $r := include "kafkaRemote.values" . | fromJson -}}
{{- if eq $r.serviceType "LoadBalancer" }}{{ int $r.port }}{{ else if eq $r.serviceType "Route" }}443{{ else }}{{ int $r.nodePort }}{{ end -}}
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
{{- if include "kafkaRemote.sasl" . }}
{{- /* KF5: the remote users log in with SCRAM-SHA-512 and are limited by ACLs; the internal and controller listeners
     stay anonymous with full rights. Remote connections log in again every 10 minutes, so a removed or rotated
     password stops working within 10 minutes (SASL connections only). */}}
- { name: KAFKA_LISTENER_NAME_REMOTE_SASL_ENABLED_MECHANISMS, value: "SCRAM-SHA-512" }
- { name: KAFKA_LISTENER_NAME_REMOTE_SCRAM___SHA___512_SASL_JAAS_CONFIG, value: "org.apache.kafka.common.security.scram.ScramLoginModule required;" }
- { name: KAFKA_AUTHORIZER_CLASS_NAME, value: "org.apache.kafka.metadata.authorizer.StandardAuthorizer" }
- { name: KAFKA_SUPER_USERS, value: "User:ANONYMOUS" }
- { name: KAFKA_CONNECTIONS_MAX_REAUTH_MS, value: "600000" }
{{- end }}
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
  Route (PR 15 V42): a ClusterIP Service (the API server refuses externalTrafficPolicy on one), then Route
  kafka-remote as a document of its own: host advertisedHost, TLS passthrough, so the router picks it by the server
  name and the broker's own certificate reaches the client.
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
  {{- if eq $r.serviceType "Route" }}
  type: ClusterIP
  {{- else }}
  type: {{ $r.serviceType }}
  externalTrafficPolicy: Cluster
  {{- end }}
  selector: { app: kafka }
  {{- if and (eq $r.serviceType "LoadBalancer") $r.loadBalancerSourceRanges }}
  loadBalancerSourceRanges: {{- toYaml $r.loadBalancerSourceRanges | nindent 4 }}
  {{- end }}
  ports:
    {{- if eq $r.serviceType "LoadBalancer" }}
    - { name: remote, port: {{ int $r.port }}, targetPort: 9094, protocol: TCP }
    {{- else if eq $r.serviceType "Route" }}
    - { name: remote, port: 9094, targetPort: 9094, protocol: TCP }
    {{- else }}
    - { name: remote, port: 9094, targetPort: 9094, nodePort: {{ int $r.nodePort }}, protocol: TCP }
    {{- end }}
{{- if eq $r.serviceType "Route" }}
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: kafka-remote
  namespace: {{ $ctx.Values.global.namespace }}
  labels: {{- .labels | nindent 4 }}
  {{- with $r.routeAnnotations }}
  annotations: {{- toYaml . | nindent 4 }}
  {{- end }}
spec:
  host: {{ $r.advertisedHost }}
  to: { kind: Service, name: kafka-remote }
  port: { targetPort: remote }
  tls: { termination: passthrough }
{{- end }}
{{- end -}}
{{- end -}}

{{- /*
  kafkaRemote.networkPolicy: NetworkPolicy allow-remote-agents-to-kafka, a document of its own starting with ---; off,
  nothing. The chart includes it where networkPolicies.enabled holds and kafka.external doesn't. Arguments: ctx,
  labels, and unrestricted (the public chart's networkPolicies.kafkaClients.unrestricted: there no policy selects
  Kafka, so all its ports are open, and one that selected it for 9094 would close 9092 to every client).
  From anywhere: NodePort traffic usually arrives NATed by the node, so a source rule would cut real agents.
  Route (PR 15 V42): allow-router-to-kafka-remote in its place: only the router (the namespaces labelled
  network.openshift.io/policy-group: ingress, as allow-from-openshift-ingress selects them) reaches 9094.
*/}}
{{- define "kafkaRemote.networkPolicy" -}}
{{- $ctx := .ctx -}}
{{- if and (include "kafkaRemote.on" $ctx) (not .unrestricted) }}
{{- $r := include "kafkaRemote.values" $ctx | fromJson }}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: {{ if eq $r.serviceType "Route" }}allow-router-to-kafka-remote{{ else }}allow-remote-agents-to-kafka{{ end }}
  namespace: {{ $ctx.Values.global.namespace }}
  labels: {{- .labels | nindent 4 }}
spec:
  podSelector:
    matchLabels: { app: kafka }
  ingress:
    {{- if eq $r.serviceType "Route" }}
    - from:
        - namespaceSelector:
            matchLabels:
              network.openshift.io/policy-group: ingress
      ports:
        - { protocol: TCP, port: 9094 }
    {{- else }}
    - ports:
        - { protocol: TCP, port: 9094 }
    {{- end }}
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
{{- /* KF5: one password per name in users (randAlphaNum 32), read back after that. A name taken out drops its key. */ -}}
{{- if and (include "kafkaRemote.sasl" .) (include "kafkaRemote.createSecrets" .) -}}
{{- $old := (lookup "v1" "Secret" $ns "kafka-remote-users").data | default dict -}}
{{- $users := dict -}}
{{- range $u := $r.users -}}
{{- $_ := set $users (toString $u) (index $old (toString $u) | default (randAlphaNum 32 | b64enc)) -}}
{{- end -}}
{{- $_ := set $m "users" $users -}}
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
{{- with $m.users }}
---
apiVersion: v1
kind: Secret
metadata:
  name: kafka-remote-users
  namespace: {{ $ns }}
  labels: {{- $.labels | nindent 4 }}
  annotations:
    helm.sh/resource-policy: keep
type: Opaque
data:
  {{- range $name, $password := . }}
  {{ $name }}: {{ $password }}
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
{{- if include "kafkaRemote.on" . -}}
{{- if include "kafkaRemote.tls" . }}
- name: kafka-remote-tls
  secret: { secretName: {{ include "kafkaRemote.tlsSecretName" . }}, optional: true }
{{- end }}
{{- if include "kafkaRemote.sasl" . }}
- name: kafka-remote-users
  secret: { secretName: kafka-remote-users, optional: true }
- name: kafka-users-tmp
  emptyDir: { medium: Memory, sizeLimit: 16Mi }
{{- end }}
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

{{- /*
  KF5, the users (SaslPlaintext and SaslSsl). kafkaRemote.usersScript: the kafka-users sidecar. It reads the users
  from the mounted Secret kafka-remote-users (one file per name), never from an env list, so a user change never
  restarts the broker. It waits for the broker on 9092, removes at start every axera-remote-* user the Secret no
  longer has, applies every user, then every 30 seconds applies only what changed (by each file's sha256) and removes
  the users gone. Per user: SCRAM-SHA-512 with 8192 iterations through --add-config-file (the file holds
  SCRAM-SHA-512=iterations=8192,password=<pw>, without brackets, mode 0600 on a memory volume, deleted right after:
  no password in argv), ALLOW Write on the literal topic *, DENY Write on the topic prefix __. It touches no user
  without the axera-remote- prefix. It never exits: a failed step logs the step, the user and the exit code and is
  tried again at the next poll. It never prints a tool's output or errors, which can echo the password. With the
  Secret not mounted (its volume is optional), it changes nothing.
*/}}
{{- define "kafkaRemote.usersScript" -}}
B=/opt/kafka/bin S=localhost:9092 U=/etc/kafka-remote-users W=/tmp/kafka-users P=axera-remote-
NAME='^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$'
umask 077
mkdir -p "$W"
log() { echo "kafka-users: $*"; }
run() {
  local step=$1 user=$2 rc
  shift 2
  "$@" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] || log "$step $user: exit $rc"
  return "$rc"
}
apply_user() {
  local n=$1 u=$P$1 f="$W/scram" pw rc
  pw=$(cat "$U/$n" 2>/dev/null)
  if ! [[ $pw =~ ^[A-Za-z0-9]{16,}$ ]]; then
    log "set the password of $u: not 16 or more letters and digits, skipped"
    return 1
  fi
  printf 'SCRAM-SHA-512=iterations=8192,password=%s\n' "$pw" > "$f"
  pw=
  run "set the password of" "$u" "$B/kafka-configs.sh" --bootstrap-server "$S" --alter --entity-type users \
    --entity-name "$u" --add-config-file "$f"
  rc=$?
  rm -f "$f"
  [ "$rc" -eq 0 ] || return 1
  run "allow writes for" "$u" "$B/kafka-acls.sh" --bootstrap-server "$S" --add --allow-principal "User:$u" \
    --operation Write --topic '*' || return 1
  run "deny internal-topic writes for" "$u" "$B/kafka-acls.sh" --bootstrap-server "$S" --add \
    --deny-principal "User:$u" --operation Write --topic __ --resource-pattern-type prefixed || return 1
}
remove_user() {
  local u=$P$1 out rc
  if ! "$B/kafka-configs.sh" --bootstrap-server "$S" --alter --entity-type users --entity-name "$u" \
    --delete-config SCRAM-SHA-512 >/dev/null 2>&1; then
    # Already gone (an earlier try removed it) is done; still there is a failure, tried again at the next poll.
    out=$("$B/kafka-configs.sh" --bootstrap-server "$S" --describe --entity-type users --entity-name "$u" 2>/dev/null)
    rc=$?
    if [ "$rc" -ne 0 ] || grep -q SCRAM-SHA-512 <<<"$out"; then
      out=
      log "remove the password of $u: exit $rc"
      return 1
    fi
    out=
  fi
  run "remove the write ACL of" "$u" "$B/kafka-acls.sh" --bootstrap-server "$S" --remove --force \
    --allow-principal "User:$u" --operation Write --topic '*' || return 1
  run "remove the deny ACL of" "$u" "$B/kafka-acls.sh" --bootstrap-server "$S" --remove --force \
    --deny-principal "User:$u" --operation Write --topic __ --resource-pattern-type prefixed || return 1
}
declare -A applied=()
swept=0 absent=0
until "$B/kafka-broker-api-versions.sh" --bootstrap-server "$S" >/dev/null 2>&1; do
  log "waiting for the broker on 9092"
  sleep 10
done
log "the broker answers on 9092"
while true; do
  if [ ! -e "$U/..data" ]; then
    [ "$absent" -eq 1 ] || log "Secret kafka-remote-users is not mounted: no change"
    absent=1
  else
    absent=0
    declare -A want=()
    for f in "$U"/*; do
      n=${f##*/}
      [ -f "$f" ] && [[ $n =~ $NAME ]] && want[$n]=$(sha256sum "$f" | cut -d' ' -f1)
    done
    if [ "$swept" -eq 0 ]; then
      if out=$("$B/kafka-configs.sh" --bootstrap-server "$S" --describe --entity-type users 2>/dev/null); then
        gone=0
        for u in $(grep -o "'$P[a-z0-9-]*'" <<<"$out" | tr -d "'" | sort -u); do
          n=${u#"$P"}
          [ -n "${want[$n]:-}" ] && continue
          remove_user "$n" && gone=$((gone + 1))
        done
        swept=1
        log "start: removed $gone users the Secret no longer has"
      else
        log "list the users: exit $?"
      fi
      out=
    fi
    done_n=0 failed=0 removed=0
    for n in "${!want[@]}"; do
      [ "${applied[$n]:-}" = "${want[$n]}" ] && continue
      if apply_user "$n"; then applied[$n]=${want[$n]}; done_n=$((done_n + 1)); log "applied $P$n"; else failed=$((failed + 1)); fi
    done
    for n in "${!applied[@]}"; do
      [ -n "${want[$n]:-}" ] && continue
      if remove_user "$n"; then unset "applied[$n]"; removed=$((removed + 1)); log "removed $P$n"; else failed=$((failed + 1)); fi
    done
    [ $((done_n + removed + failed)) -eq 0 ] || log "applied $done_n, removed $removed, failed $failed; next check in 30s"
    unset want
  fi
  sleep 30
done
{{- end -}}

{{- /*
  kafkaRemote.sidecar: the kafka-users container, a list item; off or without SASL, nothing. Arguments: ctx, image
  (the chart's rendered Kafka image) and readOnlyRoot (the chart's own read-only-root switch, as the broker has it).
  It has no probes, so it never takes the pod out of the Service. Its memory limit is twice the peak KF6 measured
  (286 MiB while applying users: one Kafka tool's JVM with -Xmx64m plus the script; at a 256Mi limit the tools ran
  under reclaim pressure), and at least 256Mi.
*/}}
{{- define "kafkaRemote.sidecar" -}}
{{- $ctx := .ctx -}}
{{- if and (include "kafkaRemote.on" $ctx) (include "kafkaRemote.sasl" $ctx) -}}
- name: kafka-users
  image: {{ .image }}
  command:
    - bash
    - -c
    - |
      {{- include "kafkaRemote.usersScript" $ctx | nindent 6 }}
  env:
    - { name: KAFKA_HEAP_OPTS, value: "-Xmx64m" }
    - { name: LOG_DIR, value: /tmp/kafka-logs }
  resources:
    requests: { cpu: 10m, memory: 128Mi }
    limits: { memory: 576Mi }
  {{- if .readOnlyRoot }}
  securityContext:
    readOnlyRootFilesystem: true
  {{- end }}
  volumeMounts:
    - { name: kafka-remote-users, mountPath: /etc/kafka-remote-users, readOnly: true }
    - { name: kafka-users-tmp, mountPath: /tmp }
{{- end -}}
{{- end -}}
