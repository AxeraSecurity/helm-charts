#!/usr/bin/env bash
# Render checks of the axera chart's frontend.cspScriptSrc (the console's Content-Security-Policy script-src mode).
#
#   tests/csp-script-src.sh
#
# On every distribution: unset renders CSP_SCRIPT_SRC "enforce" in frontend-env; enforce, report and off each render
# as given; a value outside the schema's enum fails the render; and a changed value changes the frontend pod
# template (its checksum/config annotation), so the pod rolls and the console reads the new mode at start.
# Needs helm 3 and yq v4 (github.com/mikefarah/yq). Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHART="$ROOT/charts/axera"
for tool in helm yq; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
done
export KUBECONFIG=/dev/null
fail=0
err() { echo "FAIL: $*" >&2; fail=1; }

FIXED=(--set expose.frontend.host=axera.test.invalid)
ANTHOS=(--set istio.virtualService.gateway=istio-system/axera-gateway)

render() { helm template axera "$CHART" -n axera-central "$@" 2>/dev/null; }
mode() { yq -N -r 'select(.kind=="ConfigMap" and .metadata.name=="frontend-env") | .data.CSP_SCRIPT_SRC'; }
template() { yq -N -o=json -I=0 'select(.kind=="Deployment" and .metadata.name=="frontend") | .spec.template'; }

for d in openshift k3s rke2 anthos vanilla; do
  args=(--set "global.distribution=$d" "${FIXED[@]}")
  [ "$d" = anthos ] && args+=("${ANTHOS[@]}")

  out=$(render "${args[@]}") || { err "$d: the default render fails"; continue; }
  [ "$(mode <<<"$out")" = enforce ] || err "$d: unset renders CSP_SCRIPT_SRC '$(mode <<<"$out")', want enforce"
  base=$(template <<<"$out")
  [ -n "$base" ] || { err "$d: no frontend Deployment"; continue; }

  for m in enforce report off; do
    o=$(render "${args[@]}" --set "frontend.cspScriptSrc=$m") || { err "$d: cspScriptSrc=$m fails the render"; continue; }
    [ "$(mode <<<"$o")" = "$m" ] || err "$d: cspScriptSrc=$m renders '$(mode <<<"$o")'"
    t=$(template <<<"$o")
    if [ "$m" = enforce ]; then
      [ "$t" = "$base" ] || err "$d: cspScriptSrc=enforce changes the pod template, though it renders what unset renders"
    else
      [ "$t" != "$base" ] || err "$d: cspScriptSrc=$m leaves the frontend pod template unchanged (the pod would not roll)"
    fi
  done

  if render "${args[@]}" --set frontend.cspScriptSrc=block >/dev/null; then
    err "$d: cspScriptSrc=block renders; the schema must refuse it"
  fi
done

[ "$fail" = 0 ] && echo "csp-script-src: PASS"
exit "$fail"
