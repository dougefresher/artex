#!/usr/bin/env bash
set -euo pipefail

chart=deploy/helm/artex-ops

helm version --short
yq --version
"$chart/ci/check-chart.sh"

# Published versions are immutable, so a chart change without a version bump never reaches the
# registry. On main the merge-base is HEAD and the diff is empty; publish guards main instead.
git fetch -q origin main
base=$(git merge-base origin/main HEAD)
if git diff --quiet "$base" HEAD -- "$chart" ":!$chart/ci" ":!$chart/README.md"; then
  echo "chart unchanged since $base"
  exit 0
fi
old=$(git show "$base:$chart/Chart.yaml" 2>/dev/null | yq .version)
new=$(yq .version "$chart/Chart.yaml")
if [[ $old == "$new" ]]; then
  echo "chart changed but version is still $old; bump $chart/Chart.yaml" >&2
  exit 1
fi
echo "version $old -> $new"
