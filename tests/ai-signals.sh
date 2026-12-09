#!/usr/bin/env bash
# Render checks of the axera-force chart's process.aiSignals switch (off by default).
#
#   tests/ai-signals.sh                                # every case, on every distribution's ci values
#   tests/ai-signals.sh --against axera-force-2.4.0.tgz
#       # also: off (unset or false), the chart renders exactly what the archive renders
#
# On: a second TracingPolicy, axera-force-files-<namespace> (one security_file_open hook, the file argument labelled
# axera-ai-file and its inode last, four selectors, each Post with rateLimit 5m per process), and the shipper's file
# branch; nothing else changes but the shipper's checksum. installTracingPolicy false: the branch, no policy.
# Needs helm 3 and yq v4 (github.com/mikefarah/yq). Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHART="$ROOT/charts/axera-force"
AGAINST=""
if [ "${1:-}" = "--against" ]; then
  [ -n "${2:-}" ] || { echo "usage: $0 [--against <published chart archive>]" >&2; exit 2; }
  AGAINST=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
  [ -f "$AGAINST" ] || { echo "no such archive: $2" >&2; exit 2; }
fi
for tool in helm yq; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
done
export KUBECONFIG=/dev/null

[ "$(yq -r .process.aiSignals "$CHART/values.yaml")" = false ] || { echo "FAIL: process.aiSignals is not off by default" >&2; exit 1; }
fail=0
err() { echo "FAIL: $*" >&2; fail=1; }

render() { local ci=$1; shift; helm template t "$CHART" -n axera -f "$ci" "$@" 2>/dev/null; }
policy() { yq -N 'select(.kind=="TracingPolicy" and .metadata.name=="axera-force-files-axera")'; }
lua() { yq -N -r 'select(.kind=="ConfigMap" and .metadata.name=="axera-shipper") | .data["axera-process-filter.lua"]'; }
# Everything but the files policy, the shipper's Lua and the checksum that follows it.
rest() {
  yq -N 'select((.kind == "TracingPolicy" and .metadata.name == "axera-force-files-axera") | not)
         | (select(.kind=="ConfigMap" and .metadata.name=="axera-shipper") | .data["axera-process-filter.lua"]) = "-"
         | (select(.kind=="DaemonSet") | .spec.template.metadata.annotations["checksum/shipper-config"]) = "-"'
}

WANT_SELECTORS='Prefix /dev/nvidia /dev/kfd /dev/dri/renderD /dev/neuron /dev/accel
Postfix .safetensors .gguf .onnx .pt
Prefix /var/run/secrets/ /run/secrets/
Postfix /.aws/credentials /.kube/config /.config/gcloud/application_default_credentials.json /.cache/huggingface/token /.huggingface/token /.kaggle/kaggle.json /.netrc'

for ci in "$CHART"/ci/*-values.yaml; do
  name=$(basename "$ci" -values.yaml)
  off=$(render "$ci")
  [ -n "$off" ] || { err "$name: the default render fails"; continue; }
  [ "$(render "$ci" --set process.aiSignals=false)" = "$off" ] || err "$name: false renders differently from unset"
  [ -z "$(echo "$off" | policy)" ] || err "$name: off renders the files policy"
  echo "$off" | lua | grep -q 'ai_file' && err "$name: off renders the shipper's file branch"

  on=$(render "$ci" --set process.aiSignals=true)
  p=$(echo "$on" | policy)
  [ -n "$p" ] || { err "$name: on renders no axera-force-files-axera"; continue; }
  [ "$(echo "$p" | yq -r '.spec.kprobes | length')" = 1 ] || err "$name: on, not one kprobe"
  [ "$(echo "$p" | yq -r '.spec.kprobes[0].call')" = security_file_open ] || err "$name: on, not security_file_open"
  [ "$(echo "$p" | yq -o=json -I=0 '.spec.kprobes[0].args')" = '[{"index":0,"type":"file","label":"axera-ai-file"},{"index":0,"type":"uint64","resolve":"f_inode.i_ino","label":"inode"}]' ] \
    || err "$name: on, the arguments are not the labelled file and its inode"
  got=$(echo "$p" | yq -r '.spec.kprobes[0].selectors[] | .matchArgs[0].operator + " " + (.matchArgs[0].values | join(" "))')
  [ "$got" = "$WANT_SELECTORS" ] || err "$name: on, the selectors are
$got"
  [ "$(echo "$p" | yq -r '[.spec.kprobes[0].selectors[] | .matchActions[0] | .action + " " + .rateLimit + " " + .rateLimitScope] | unique | join(",")')" = "Post 5m process" ] \
    || err "$name: on, not every selector posts at most once per process every 5m"
  [ "$(echo "$p" | yq -r '[.spec.kprobes[0].selectors[] | .matchNamespaces[0].namespace + .matchNamespaces[0].operator + .matchNamespaces[0].values[0]] | unique | join(",")')" = "MntNotInhost_ns" ] \
    || err "$name: on, host processes are not left out"
  [ "$(echo "$p" | yq -r '.spec.podSelector')" = null ] || err "$name: on, an empty podSelector is rendered"
  echo "$on" | lua | grep -q 'a\["label"\] == "axera-ai-file"' || err "$name: on, no file branch in the shipper"
  [ "$(echo "$on" | rest)" = "$(echo "$off" | rest)" ] || err "$name: on changes more than the policy, the Lua and the shipper checksum"

  # host processes on: no Mnt filter; a pod selector applies
  h=$(render "$ci" --set process.aiSignals=true --set process.observe.hostProcesses=true \
        --set process.tracingPolicyPodSelector.matchLabels.app=trainer | policy)
  [ "$(echo "$h" | yq -r '[.spec.kprobes[0].selectors[] | select(.matchNamespaces != null)] | length')" = 0 ] \
    || err "$name: hostProcesses on still filters host_ns"
  [ "$(echo "$h" | yq -r '.spec.podSelector.matchLabels.app')" = trainer ] || err "$name: tracingPolicyPodSelector is not applied"

  # installTracingPolicy false: the branch, no policy
  n=$(render "$ci" --set process.aiSignals=true --set process.installTracingPolicy=false)
  [ -z "$(echo "$n" | policy)" ] || err "$name: installTracingPolicy false renders the files policy"
  echo "$n" | lua | grep -q 'ai_file' || err "$name: installTracingPolicy false drops the shipper's file branch"

  # a value other than true is refused by the schema
  render "$ci" --set process.aiSignals=yes >/dev/null && err "$name: aiSignals=yes renders"

  if [ -n "$AGAINST" ]; then
    y=$(helm template t "$AGAINST" -n axera -f "$ci" 2>/dev/null)
    [ -n "$y" ] && [ "$off" = "$y" ] || err "$name: off, the render differs from $(basename "$AGAINST")"
  fi
  echo "ok   $name"
done
[ "$fail" = 0 ] && echo "ALL OK" || exit 1
