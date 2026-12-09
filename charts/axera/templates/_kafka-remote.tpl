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
