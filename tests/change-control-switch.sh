#!/usr/bin/env bash
# The traffic-rule change-control switch (3.7.0) in charts/axera: app.mesh.trafficPolicies.enforceChangeControl reaches
# Radar's radar-app-config as Radar__Mesh__TrafficPolicies__EnforceChangeControl, and only when set. Unset, nothing is
# rendered and Radar's own default (on) applies; true and false each add exactly that one line; a value that is not a
# boolean is refused by the schema; the key never goes to the shared axera-app-config.
#
#   tests/change-control-switch.sh
#
# Needs helm 3. Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
export KUBECONFIG=/dev/null
WORK=$(mktemp -d "${TMPDIR:-/tmp}/axera-change-control.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

KEY=Radar__Mesh__TrafficPolicies__EnforceChangeControl
fail=0

# the ConfigMap named $1 from a rendered templates/11-configmaps.yaml on stdin
configmap() { awk -v want="  name: $1" '/^---/ { if (hit) print doc; doc = ""; hit = 0; next } { doc = doc $0 "\n"; if ($0 == want) hit = 1 } END { if (hit) print doc }'; }
render() { helm template x "$ROOT/charts/axera" --show-only templates/11-configmaps.yaml --set expose.frontend.host=axera.example.test "$@"; }

render > "$WORK/unset.yaml"
configmap radar-app-config < "$WORK/unset.yaml" > "$WORK/unset-radar.yaml"
[ -s "$WORK/unset-radar.yaml" ] || { echo "FAIL radar-app-config not rendered"; exit 1; }
if grep -q "$KEY" "$WORK/unset.yaml"; then echo "FAIL unset renders $KEY"; fail=1; else echo "ok   unset renders no $KEY (Radar's default applies)"; fi

for v in false true; do
  render --set "app.mesh.trafficPolicies.enforceChangeControl=$v" > "$WORK/$v.yaml"
  configmap radar-app-config < "$WORK/$v.yaml" > "$WORK/$v-radar.yaml"
  added=$(diff "$WORK/unset-radar.yaml" "$WORK/$v-radar.yaml" | grep -E '^[<>]' || true)
  if [ "$added" = "> $(printf '  %s: "%s"' "$KEY" "$v")" ]; then
    echo "ok   $v adds only $KEY: \"$v\" to radar-app-config"
  else
    echo "FAIL $v: radar-app-config differs from unset by:"; echo "$added" | head -10; fail=1
  fi
  if configmap axera-app-config < "$WORK/$v.yaml" | grep -q "$KEY"; then echo "FAIL $v: axera-app-config carries $KEY"; fail=1; fi
done

if render --set-string app.mesh.trafficPolicies.enforceChangeControl=off > "$WORK/string.yaml" 2> "$WORK/string.err"; then
  echo "FAIL a string value renders; the schema must refuse it"; fail=1
elif grep -q -i 'enforceChangeControl' "$WORK/string.err"; then
  echo "ok   a string value is refused by the schema"
else
  echo "FAIL a string value fails for another reason:"; head -3 "$WORK/string.err"; fail=1
fi
exit "$fail"
