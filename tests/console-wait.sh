#!/usr/bin/env bash
# Console rollout order (3.7.0) in charts/axera: from console 19.17.0 on, the frontend pod waits in its
# wait-for-backend init container until API and Radar answer as its release or later. The init container renders
# for a console that is 19.17.0 or later by images.frontend.tag, or by frontend.imageVersion when that is set; an
# earlier console, or a tag that is not a version, starts without waiting. The init container runs the console's
# image with the console's resources and the chart's read-only, hardened container context.
#
#   tests/console-wait.sh
#
# Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
export KUBECONFIG=/dev/null
WORK=$(mktemp -d "${TMPDIR:-/tmp}/axera-console-wait.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
fail=0

render() { helm template x "$ROOT/charts/axera" --show-only templates/45-frontend.yaml --set expose.frontend.host=axera.example.test "$@"; }
# The init container's lines: from its name to the pod's containers.
init_block() { awk '/- name: wait-for-backend/{f=1} f&&/^      containers:/{exit} f' "$1"; }

check() {
  local want=$1 label=$2 got; shift 2
  if ! render "$@" > "$WORK/out.yaml" 2> "$WORK/err"; then echo "FAIL $label: does not render:"; head -3 "$WORK/err"; fail=1; return; fi
  if grep -q 'name: wait-for-backend' "$WORK/out.yaml"; then got=wait; else got=none; fi
  if [ "$got" = "$want" ]; then echo "ok   $label: $got"; else echo "FAIL $label: $got, want $want"; fail=1; fi
}

check none "tag v19.16.0" --set images.frontend.tag=v19.16.0
check wait "tag v19.17.0" --set images.frontend.tag=v19.17.0
check wait "tag 19.17.0" --set images.frontend.tag=19.17.0
check wait "tag 19.17.0-rc.1" --set images.frontend.tag=19.17.0-rc.1
check wait "tag 20.0.0" --set images.frontend.tag=20.0.0
check none "tag latest" --set images.frontend.tag=latest
check wait "imageVersion 19.17.0 over tag latest" --set images.frontend.tag=latest --set frontend.imageVersion=19.17.0
check none "imageVersion 19.16.0 over tag v19.17.0" --set images.frontend.tag=v19.17.0 --set frontend.imageVersion=19.16.0
check none "imageVersion empty over tag v19.17.0" --set images.frontend.tag=v19.17.0 --set-string frontend.imageVersion=

expect() { if grep -q -F -- "$2" "$WORK/init.yaml"; then echo "ok   $1"; else echo "FAIL $1: no [$2]"; fail=1; fi; }
render --set images.frontend.tag=v19.17.0 --set global.distribution=k3s --set resources.frontend.requests.cpu=123m > "$WORK/wait.yaml"
init_block "$WORK/wait.yaml" > "$WORK/init.yaml"
expect "command" 'command: ["node", "/app/wait-backend.mjs"]'
expect "API URL" '{ name: AXERA_API_URL, value: "http://api:8080" }'
expect "Radar URL" '{ name: AXERA_RADAR_URL, value: "http://radar:8080" }'
expect "the console's resources" 'cpu: 123m'
expect "read-only root" 'readOnlyRootFilesystem: true'
expect "hardened" 'allowPrivilegeEscalation: false'
main_image=$(awk '/- name: frontend$/{f=1} f&&/image:/{print $2; exit}' "$WORK/wait.yaml")
init_image=$(awk '/image:/{print $2; exit}' "$WORK/init.yaml")
if [ -n "$main_image" ] && [ "$main_image" = "$init_image" ]; then echo "ok   the console's image"; else echo "FAIL images differ: init [$init_image] console [$main_image]"; fail=1; fi

render --set images.frontend.tag=v19.17.0 --set podSecurity.readOnlyRootFilesystem=false --set podSecurity.hardenAppContainers=false > "$WORK/off.yaml"
init_block "$WORK/off.yaml" > "$WORK/init.yaml"
if grep -q 'securityContext' "$WORK/init.yaml"; then echo "FAIL both switches off: the init container still has a securityContext"; fail=1; else echo "ok   both switches off: no container securityContext"; fi
exit "$fail"
