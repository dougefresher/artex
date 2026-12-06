#!/usr/bin/env bash
# Lint and render the chart, then fail if the Deployment sets an env var the Go code no longer
# reads: an upstream rename otherwise leaves the setting silently ignored.
set -euo pipefail

chart=$(cd "$(dirname "$0")/.." && pwd)
root=$(git -C "$chart" rev-parse --show-toplevel)
values=$chart/ci/test-values.yaml

helm lint "$chart" -f "$values"

names=$(mktemp)
trap 'rm -f "$names"' EXIT
for provider in openai openai-responses anthropic bedrock-gateway ollama; do
  key=ci-llm
  [[ $provider == ollama ]] && key="" # the chart refuses a key for ollama
  helm template ci "$chart" -n ci -f "$values" \
    --set llm.gateway.provider="$provider" --set llm.gateway.existingSecret="$key" \
    | yq 'select(.kind == "Deployment") | .spec.template.spec.containers[].env[].name' >>"$names"
done

missing=0
while read -r name; do
  if git -C "$root" grep -qF "\"$name\"" -- '*.go' ':!*_test.go'; then
    echo "ok       $name"
  else
    echo "MISSING  $name: set by the chart, not read by any Go source" >&2
    missing=1
  fi
done < <(sort -u "$names")
exit "$missing"
