#!/usr/bin/env bash
# The route-write switch (PR 15 V13, F11) in charts/axera and charts/axera-force. Off (the default), each chart's
# integration RBAC renders byte for byte as the base ref's, but for the two labels that carry the chart's own version
# (a release changes them on every object); on (integration.routeWrite.enabled=true), the only change
# is ClusterRole and ClusterRoleBinding axera-integration-route-write-<namespace>: "patch" on route.openshift.io
# routes for axera-integration-sa, nothing else (tests/route-write-on-check.py, a copy of the backend's script).
#
#   tests/route-write-offswitch.sh [base-ref]     (default origin/main)
#
# Needs helm 3, git and python3. Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BASE="${1:-origin/main}"
export KUBECONFIG=/dev/null
WORK=$(mktemp -d "${TMPDIR:-/tmp}/axera-route-write.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
git -C "$ROOT" archive "$BASE" charts/axera charts/axera-force | tar -x -C "$WORK"

fail=0
# chart, its integration RBAC template, the values each render needs
check() {
  local chart=$1 template=$2
  shift 2
  render() {
    helm template x "$1" --show-only "templates/$template" "${@:2}" 2>/dev/null |
      sed -E '/^ +(helm\.sh\/chart|app\.kubernetes\.io\/version): /d'
  }
  render "$WORK/charts/$chart" "$@" > "$WORK/base.yaml" || { echo "FAIL $chart: $BASE's chart doesn't render"; fail=1; return; }
  render "$ROOT/charts/$chart" "$@" > "$WORK/off.yaml" || { echo "FAIL $chart: doesn't render off"; fail=1; return; }
  render "$ROOT/charts/$chart" "$@" --set integration.routeWrite.enabled=true > "$WORK/on.yaml" || { echo "FAIL $chart: doesn't render on"; fail=1; return; }
  [ -s "$WORK/off.yaml" ] || { echo "FAIL $chart: nothing rendered"; fail=1; return; }
  if cmp -s "$WORK/base.yaml" "$WORK/off.yaml"; then
    echo "ok   $chart: off renders as $BASE"
  else
    echo "FAIL $chart: off differs from $BASE"
    diff "$WORK/base.yaml" "$WORK/off.yaml" | head -20 || true
    fail=1
  fi
  if python3 "$ROOT/tests/route-write-on-check.py" "$WORK/off.yaml" "$WORK/on.yaml"; then
    echo "ok   $chart: on adds only the route-write ClusterRole and binding"
  else
    echo "FAIL $chart: on differs from off by more than the route-write ClusterRole and binding"
    fail=1
  fi
}

check axera 02-integration-rbac.yaml --set expose.frontend.host=axera.example.test
check axera-force 05-integration-rbac.yaml --namespace axera --set integration.create=true --set clusterName=cluster-a --set kafka.bootstrapServers=kafka.example.test:9092 --set global.distribution=openshift --set podCIDR=10.128.0.0/14
exit "$fail"
