#!/usr/bin/env bash
# Radar's request diagnostics (3.7.0) in charts/axera: "completed in N ms" at Information is the only server-side read
# time a log carries, so at a default level above Information (Warning, the chart's default; Error; Fatal)
# axera-app-config keeps the Radar.Diagnostics category at Information. At Information or Debug nothing is added, and
# an explicit logging.overrides entry for Radar.Diagnostics always wins.
#
#   tests/radar-diagnostics-level.sh
#
# Needs helm 3. Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
export KUBECONFIG=/dev/null
fail=0

KEY='Serilog__MinimumLevel__Override__Radar.Diagnostics'
# the axera-app-config ConfigMap from a rendered templates/11-configmaps.yaml on stdin
shared() { awk '/^---/ { if (hit) print doc; doc = ""; hit = 0; next } { doc = doc $0 "\n"; if ($0 == "  name: axera-app-config") hit = 1 } END { if (hit) print doc }'; }
lines() { helm template x "$ROOT/charts/axera" --show-only templates/11-configmaps.yaml --set expose.frontend.host=axera.example.test "$@" | shared | grep -F "  $KEY:" || true; }

check() { # $1 label, $2 wanted line ("" = none), rest: helm args
  local label=$1 want=$2; shift 2
  local got; got=$(lines "$@")
  if [ "$got" = "$want" ]; then echo "ok   $label: ${want:-no $KEY}"; else echo "FAIL $label: got [${got}], want [${want}]"; fail=1; fi
}

info="  $KEY: \"Information\""
check "default level (Warning)" "$info"
for lvl in Warning Error Fatal; do check "level $lvl" "$info" --set logging.level=$lvl; done
for lvl in Information Debug; do check "level $lvl" "" --set logging.level=$lvl; done
check "explicit override wins at Warning" "  $KEY: \"Warning\"" --set 'logging.overrides.Radar\.Diagnostics=Warning'
check "explicit override wins at Debug" "  $KEY: \"Error\"" --set logging.level=Debug --set 'logging.overrides.Radar\.Diagnostics=Error'
exit "$fail"
