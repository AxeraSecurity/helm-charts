#!/usr/bin/env bash
# The loaded-code console-apply switch (3.7.0) in charts/axera: app.reachability.loadedCodeConsoleApply reaches Radar's
# radar-app-config as Reachability__LoadedCode__ConsoleApply, the key Radar reads at start (default off). Off by
# default: the default and false render "false"; a null block renders no key, so Radar's own default (off) applies;
# true renders "true", changes only that line and rolls Radar (its config checksum changes); a value that is not a
# boolean is refused by the schema; the key never goes to the shared axera-app-config. The template block is the
# operator chart's, word for word.
#
#   tests/loaded-code-console-apply.sh
#
# Needs helm 3. Renders only (helm template): no cluster is contacted.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
export KUBECONFIG=/dev/null
WORK=$(mktemp -d "${TMPDIR:-/tmp}/axera-loaded-code.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

KEY=Reachability__LoadedCode__ConsoleApply
fail=0

# the ConfigMap named $1 from a rendered templates/11-configmaps.yaml on stdin
configmap() { awk -v want="  name: $1" '/^---/ { if (hit) print doc; doc = ""; hit = 0; next } { doc = doc $0 "\n"; if ($0 == want) hit = 1 } END { if (hit) print doc }'; }
render() { helm template x "$ROOT/charts/axera" --show-only templates/11-configmaps.yaml --set expose.frontend.host=axera.example.test "$@"; }
radar_checksum() { helm template x "$ROOT/charts/axera" --show-only templates/43-radar.yaml --set expose.frontend.host=axera.example.test "$@" | grep 'checksum/config:'; }

render > "$WORK/default.yaml"
configmap radar-app-config < "$WORK/default.yaml" > "$WORK/default-radar.yaml"
[ -s "$WORK/default-radar.yaml" ] || { echo "FAIL radar-app-config not rendered"; exit 1; }

got=$(render --set app.reachability=null | configmap radar-app-config | grep -E "^  $KEY:" || true)
if [ -z "$got" ]; then echo "ok   null renders no $KEY (Radar's default, off)"; else echo "FAIL null renders [$got]; Radar's own default must apply"; fail=1; fi

for c in default false; do
  case $c in
    default) args=() ;;
    false) args=(--set app.reachability.loadedCodeConsoleApply=false) ;;
  esac
  got=$(render ${args[@]+"${args[@]}"} | configmap radar-app-config | grep -E "^  $KEY:" || true)
  if [ "$got" = "  $KEY: \"false\"" ]; then echo "ok   $c renders $KEY: \"false\""; else echo "FAIL $c renders [$got], want $KEY: \"false\""; fail=1; fi
done

render --set app.reachability.loadedCodeConsoleApply=true > "$WORK/true.yaml"
configmap radar-app-config < "$WORK/true.yaml" > "$WORK/true-radar.yaml"
changed=$(diff "$WORK/default-radar.yaml" "$WORK/true-radar.yaml" | grep -E '^[<>]' || true)
if [ "$changed" = "$(printf '<   %s: "false"\n>   %s: "true"' "$KEY" "$KEY")" ]; then
  echo "ok   true changes only $KEY to \"true\" in radar-app-config"
else
  echo "FAIL true: radar-app-config differs from the default by:"; echo "$changed" | head -10; fail=1
fi
if [ "$(radar_checksum)" != "$(radar_checksum --set app.reachability.loadedCodeConsoleApply=true)" ]; then
  echo "ok   true changes radar's checksum/config, so Radar rolls"
else
  echo "FAIL true leaves radar's checksum/config unchanged; Radar would keep the old value"; fail=1
fi
for f in default true; do
  if configmap axera-app-config < "$WORK/$f.yaml" | grep -q "$KEY"; then echo "FAIL $f: axera-app-config carries $KEY"; fail=1; fi
done

if render --set-string app.reachability.loadedCodeConsoleApply=yes > "$WORK/string.yaml" 2> "$WORK/string.err"; then
  echo "FAIL a string value renders; the schema must refuse it"; fail=1
elif grep -q 'loadedCodeConsoleApply' "$WORK/string.err"; then
  echo "ok   a string value is refused by the schema"
else
  echo "FAIL a string value fails for another reason:"; head -3 "$WORK/string.err"; fail=1
fi
exit "$fail"
