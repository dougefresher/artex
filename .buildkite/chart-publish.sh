#!/usr/bin/env bash
set -euo pipefail

chart=deploy/helm/artex-ops
: "${HELM_REGISTRY:?HELM_REGISTRY is required}"
agent=${BUILDKITE_AGENT_BIN:-/workspace/buildkite-agent}

name=$(yq .name "$chart/Chart.yaml")
version=$(yq .version "$chart/Chart.yaml")
ref="oci://$HELM_REGISTRY/$name"

# The registry is private, so the existence lookup needs the login too. Package first: the OIDC
# token lives 300s at most.
helm package "$chart" -d dist
token=$("$agent" oidc request-token --audience "https://$HELM_REGISTRY" --lifetime 300)
: "${token:?failed to mint Buildkite OIDC token}"
printf '%s' "$token" | helm registry login "${HELM_OCI_HOSTNAME:?}" -u buildkite --password-stdin

# Fail closed: only "not found" means unpublished. Treating any lookup error as absent would
# re-push and move an immutable version to a new digest.
if lookup=$(helm show chart "$ref" --version "$version" 2>&1 >/dev/null); then
  echo "$name $version already published; bump $chart/Chart.yaml to publish"
  exit 0
elif ! grep -qi 'not found' <<<"$lookup"; then
  echo "registry lookup failed: $lookup" >&2
  exit 1
fi

out=$(helm push "dist/$name-$version.tgz" "oci://$HELM_REGISTRY" 2>&1)
echo "$out"
digest=$(grep -oE 'sha256:[0-9a-f]{64}' <<<"$out" | head -1)
[[ -n $digest ]] || {
  echo "no digest in helm push output" >&2
  exit 1
}
"$agent" annotate --style success --context "chart-$name" \
  "### :helm: \`$ref\`
- \`$version\`
- \`$digest\`"
