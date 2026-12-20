#!/usr/bin/env bash
# kafka.clusters names (3.7.0) in charts/axera: Radar derives Kafka topic names from each one ("<cluster>",
# "<cluster>-process", "<cluster>-dns"), so the schema takes what a topic name can hold, as the operator's CRD does:
# letters, digits, ".", "_" and "-", 1 to 240 characters ("-process" adds 8 and Kafka's limit is 249). Valid names
# render; anything else is refused by the schema, naming kafka.clusters.
#
#   tests/kafka-cluster-names.sh
#
# Needs helm 3.10+ (--set-json). Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
export KUBECONFIG=/dev/null
WORK=$(mktemp -d "${TMPDIR:-/tmp}/axera-kafka-clusters.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
fail=0

render() { helm template x "$ROOT/charts/axera" --show-only templates/11-configmaps.yaml --set expose.frontend.host=axera.example.test --set-json "kafka.clusters=$1"; }
long() { printf 'a%.0s' $(seq 1 "$1"); }

for names in '["prod-1","edge.b","a_B9"]' "[\"$(long 240)\"]"; do
  if render "$names" > /dev/null 2> "$WORK/ok.err"; then echo "ok   renders ${names:0:40}"; else echo "FAIL refuses ${names:0:40}:"; head -3 "$WORK/ok.err"; fail=1; fi
done

for names in '["bad name"]' '["a/b"]' '["ns:x"]' '[""]' '["çay"]' "[\"$(long 241)\"]"; do
  if render "$names" > /dev/null 2> "$WORK/bad.err"; then
    echo "FAIL renders ${names:0:40}; the schema must refuse it"; fail=1
  elif grep -q 'clusters' "$WORK/bad.err"; then
    echo "ok   refuses ${names:0:40}"
  else
    echo "FAIL ${names:0:40} fails for another reason:"; head -3 "$WORK/bad.err"; fail=1
  fi
done
exit "$fail"
