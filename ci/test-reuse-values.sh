#!/usr/bin/env bash
# Renders the chart the way `helm upgrade --reuse-values` does from the last
# released chart: Helm then uses the values of the release being upgraded as the
# chart's values, so a value added since that release has no default at all.
# A template that reads a field of such a value (`.Values.x.y` with x missing)
# fails the whole upgrade with "nil pointer evaluating interface {}.y".
#
# For each scenario, the chart is rendered twice with the same --set flags:
#   - with its own values.yaml (a fresh install);
#   - with values.yaml replaced by the previous release's (an upgrade with
#     --reuse-values).
# The second render must succeed and produce the same objects (kind and name)
# as the first, so a new feature that is on by default is not silently lost.
#
# PREVIOUS_TAG picks the release (default: the newest arcadedb-* git tag).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HELM="${HELM:-helm}"
CHART="$ROOT/charts/arcadedb"

if [[ -z "${PREVIOUS_TAG:-}" ]]; then
  git -C "$ROOT" fetch --quiet --tags origin 2>/dev/null || true
  PREVIOUS_TAG=$(git -C "$ROOT" tag -l 'arcadedb-*' --sort=-v:refname | head -1)
fi
[[ -n "$PREVIOUS_TAG" ]] || { echo "No arcadedb-* tag found; set PREVIOUS_TAG"; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cp -R "$CHART" "$WORK/reuse"
git -C "$ROOT" show "$PREVIOUS_TAG:charts/arcadedb/values.yaml" > "$WORK/reuse/values.yaml"

# name|--set flags. Only values that exist in the previous release: an upgrade
# that sets a new value with --reuse-values still lacks that value's siblings.
SCENARIOS=(
  "single-node|"
  "ha-3|--set replicaCount=3"
  "ha-5|--set replicaCount=5"
  "autoscaling|--set autoscaling.enabled=true --set autoscaling.minReplicas=3 --set autoscaling.maxReplicas=5"
  "native-ha|--set replicaCount=3 --set image.flavor=native"
  "persistence-off|--set replicaCount=3 --set persistence.enabled=false"
)

objects() { awk '/^kind: /{k=$2} /^  name: /{if(k){print k"/"$2; k=""}}' "$1" | sort; }

FAILURES=0
for s in "${SCENARIOS[@]}"; do
  name=${s%%|*}; read -r -a flags <<< "${s#*|}"
  if ! "$HELM" template my-release "$CHART" "${flags[@]}" > "$WORK/$name.fresh.yaml" 2> "$WORK/$name.fresh.err"; then
    echo "FAIL [$name] fresh install does not render:"; cat "$WORK/$name.fresh.err"; FAILURES=$((FAILURES + 1)); continue
  fi
  if ! "$HELM" template my-release "$WORK/reuse" "${flags[@]}" > "$WORK/$name.reuse.yaml" 2> "$WORK/$name.reuse.err"; then
    echo "FAIL [$name] upgrade from $PREVIOUS_TAG with --reuse-values does not render:"
    sed 's/^/    /' "$WORK/$name.reuse.err"; FAILURES=$((FAILURES + 1)); continue
  fi
  if ! diff <(objects "$WORK/$name.fresh.yaml") <(objects "$WORK/$name.reuse.yaml") > "$WORK/$name.diff"; then
    echo "FAIL [$name] upgrade from $PREVIOUS_TAG with --reuse-values renders other objects than a fresh install (< fresh, > reuse):"
    sed 's/^/    /' "$WORK/$name.diff"; FAILURES=$((FAILURES + 1)); continue
  fi
  echo "ok   [$name]"
done

if (( FAILURES )); then echo "$FAILURES scenario(s) failed against $PREVIOUS_TAG values"; exit 1; fi
echo "All scenarios render with the $PREVIOUS_TAG values (helm upgrade --reuse-values)."
