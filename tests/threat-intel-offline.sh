#!/usr/bin/env bash
# The threat-intel offline profile (3.6.0) in charts/axera: app.threatIntel.offline reaches the API Deployment as
# ThreatIntel__Feeds__Offline, the key the API reads at start (default false). When true the API downloads no feed on
# its own, at start or on the schedule; the bundled lists serve and Refresh now downloads the enabled feeds only. The
# default (null) renders no key, so the API's own default (online) applies and an existing install renders as before;
# true and false render as set; a value that is not a boolean is refused by the schema. The template block is the
# operator chart's, word for word.
#
#   tests/threat-intel-offline.sh
#
# Needs helm 3. Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
export KUBECONFIG=/dev/null
KEY=ThreatIntel__Feeds__Offline
fail=0

render() { helm template x "$ROOT/charts/axera" --show-only templates/40-api.yaml --set expose.frontend.host=axera.example.test "$@"; }

if render | grep -q "$KEY"; then echo "FAIL default renders $KEY; the API's own default (online) must apply"; fail=1; else echo "ok   default renders no $KEY"; fi

for v in true false; do
  if render --set "app.threatIntel.offline=$v" | grep -qF "{ name: $KEY, value: \"$v\" }"; then
    echo "ok   app.threatIntel.offline=$v renders $KEY=\"$v\""
  else
    echo "FAIL app.threatIntel.offline=$v does not render $KEY=\"$v\""; fail=1
  fi
done

if render --set-string app.threatIntel.offline=yes >/dev/null 2>&1; then
  echo "FAIL a string offline value was accepted; the schema must refuse it"; fail=1
else
  echo "ok   a string offline value is refused"
fi

exit $fail
