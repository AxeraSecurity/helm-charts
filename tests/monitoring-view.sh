#!/usr/bin/env bash
# integration.monitoringView.enabled in both charts: the binding to OpenShift's cluster-monitoring-view renders on
# OpenShift unless it is switched off, and a value that isn't a boolean is refused ("FALSE" used to leave it on).
#
#   tests/monitoring-view.sh
#
# Needs helm 3. Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
export KUBECONFIG=/dev/null
fail=0
render() { helm template x "$ROOT/charts/axera" --namespace axera-central --set expose.frontend.host=axera.example.test "$@" 2>&1; }
bindings() { render "$@" | grep -c '^  name: axera-integration-monitoring-view-axera-central$' || true; }
check() { # <label> <bindings wanted> <helm arguments>
  local label=$1 want=$2 got; shift 2
  got=$(bindings "$@")
  if [ "$got" = "$want" ]; then echo "ok   $label"; else echo "FAIL $label: $got bindings, want $want"; fail=1; fi
}
OPENSHIFT=(--api-versions config.openshift.io/v1)
check "OpenShift, nothing set: bound" 1 "${OPENSHIFT[@]}"
check "OpenShift, true: bound" 1 "${OPENSHIFT[@]}" --set integration.monitoringView.enabled=true
check "OpenShift, false: not bound" 0 "${OPENSHIFT[@]}" --set integration.monitoringView.enabled=false
check "OpenShift, least privilege: still bound, it only reads" 1 "${OPENSHIFT[@]}" --set integration.leastPrivilege=true
check "another platform: not bound" 0
for text in FALSE false; do
  out=$(render "${OPENSHIFT[@]}" --set-string "integration.monitoringView.enabled=$text" || true)
  case "$out" in
    *"integration.monitoringView.enabled: Invalid type. Expected: boolean, given: string"*) echo "ok   the text \"$text\": refused, and the message names the setting" ;;
    *) echo "FAIL the text \"$text\" was taken: $(tail -1 <<< "$out")"; fail=1 ;;
  esac
done

# The agent chart, for a cluster registered with its token.
AGENT="$ROOT/charts/axera-force"
agent() { helm template x "$AGENT" --namespace axera "$@" 2>&1; }
check_agent() { # <label> <bindings wanted> <helm arguments>
  local label=$1 want=$2 got; shift 2
  got=$(agent "$@" | grep -c '^  name: axera-integration-monitoring-view-axera$' || true)
  if [ "$got" = "$want" ]; then echo "ok   agent chart, $label"; else echo "FAIL agent chart, $label: $got bindings, want $want"; fail=1; fi
}
OCP=(-f "$AGENT/ci/openshift-values.yaml")
check_agent "OpenShift, nothing set: bound" 1 "${OCP[@]}"
check_agent "OpenShift, false: not bound" 0 "${OCP[@]}" --set integration.monitoringView.enabled=false
check_agent "OpenShift, least privilege: still bound" 1 "${OCP[@]}" --set integration.leastPrivilege=true
check_agent "OpenShift, no identity of its own: not bound" 0 "${OCP[@]}" --set integration.create=false --set 'capture.integrationNamespaces={axera-central}'
check_agent "another platform: not bound" 0 -f "$AGENT/ci/vanilla-values.yaml"
out=$(agent "${OCP[@]}" --set-string integration.monitoringView.enabled=FALSE || true)
case "$out" in
  *"integration.monitoringView.enabled: Invalid type. Expected: boolean, given: string"*) echo "ok   agent chart, the text \"FALSE\": refused" ;;
  *) echo "FAIL agent chart took the text \"FALSE\": $(tail -1 <<< "$out")"; fail=1 ;;
esac
exit "$fail"
