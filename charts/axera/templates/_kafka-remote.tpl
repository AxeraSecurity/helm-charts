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
