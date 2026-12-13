#!/usr/bin/env bash
# The route-write switch (PR 15 V13, F11) in charts/axera and charts/axera-force. Off (the default), each chart's
# integration RBAC renders byte for byte as the base ref's; on (integration.routeWrite.enabled=true), the only change
# is "patch" added to the route.openshift.io routes rule.
#
#   tests/route-write-offswitch.sh [base-ref]     (default origin/main)
#
# Needs helm 3 and git. Renders only (helm template): no cluster is contacted.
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
  render() { helm template x "$1" --show-only "templates/$template" "${@:2}" 2>/dev/null; }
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
  if ! awk '{ if (prev ~ /resources: \["routes"\]$/ && $0 ~ /verbs: \["get", "list", "watch"\]$/) { sub(/"watch"\]$/, "\"watch\", \"patch\"]"); n++ } print; prev = $0 }
            END { if (n != 1) exit 3 }' "$WORK/off.yaml" > "$WORK/expected.yaml"; then
    echo "FAIL $chart: the routes rule wasn't found once"
    fail=1
    return
  fi
  if cmp -s "$WORK/expected.yaml" "$WORK/on.yaml"; then
    echo "ok   $chart: on adds only \"patch\" on routes"
  else
    echo "FAIL $chart: on differs from off by more than \"patch\" on routes"
    diff "$WORK/expected.yaml" "$WORK/on.yaml" | head -20 || true
    fail=1
  fi
}

check axera 02-integration-rbac.yaml --set expose.frontend.host=axera.example.test
check axera-force 05-integration-rbac.yaml --namespace axera --set integration.create=true --set clusterName=cluster-a --set kafka.bootstrapServers=kafka.example.test:9092 --set global.distribution=openshift --set podCIDR=10.128.0.0/14
exit "$fail"
