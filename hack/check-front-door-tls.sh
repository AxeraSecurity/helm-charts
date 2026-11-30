#!/usr/bin/env bash
# PR 9 item 8d: every front door of the axera chart redirects or refuses http when TLS is on.
# Offline: helm template only (KUBECONFIG=/dev/null), never a cluster. Exit 1 on the first failure.
set -uo pipefail
export KUBECONFIG=/dev/null
c="${1:-charts/axera}"
fail() { echo "FAIL: $*" >&2; exit 1; }
render() { helm template t "$c" --namespace axera-central "$@" 2>&1; }

# Ingress, TLS on (the default) and no host: refused with a message that says what to set.
out=$(render --set expose.type=Ingress) && fail "Ingress + tls without a host rendered (it would serve http)"
grep -q "expose.frontend.host" <<<"$out" || fail "the refusal does not name expose.frontend.host: $out"

# Ingress, TLS on, a host: spec.tls lists it and nginx redirects http.
out=$(render --set expose.type=Ingress --set expose.frontend.host=axera.example.test) || fail "Ingress + tls + host: $out"
grep -q "nginx.ingress.kubernetes.io/ssl-redirect: \"true\"" <<<"$out" || fail "no ssl-redirect on the TLS Ingress"
grep -A3 "^  tls:" <<<"$out" | grep -q "axera.example.test" || fail "spec.tls does not list the host"

# Traefik with TLS and a host: the router listens on websecure only (http answers 404).
out=$(render --set expose.type=Ingress --set expose.frontend.host=axera.example.test --set expose.ingress.className=traefik) || fail "traefik: $out"
grep -q "router.entrypoints: websecure" <<<"$out" || fail "the Traefik Ingress also listens on plain http"

# Plain http is still possible, but only when asked for: tls=false.
render --set expose.type=Ingress --set expose.frontend.tls=false >/dev/null || fail "tls=false without a host must render"

# OpenShift Routes: edge termination and Redirect on every Route.
out=$(render --set global.distribution=openshift --set expose.type=Route) || fail "Route render: $out"
n=$(grep -c "insecureEdgeTerminationPolicy: Redirect" <<<"$out"); r=$(grep -c "^kind: Route" <<<"$out")
[ "$n" -ge 1 ] && [ "$n" -eq "$r" ] || fail "$r Route(s), $n with insecureEdgeTerminationPolicy: Redirect"

echo "front door TLS: OK"
