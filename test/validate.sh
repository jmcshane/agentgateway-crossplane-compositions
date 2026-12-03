#!/usr/bin/env bash
# Offline check for every example:
#   1. crossplane render  runs the Composition (needs Docker for the function)
#   2. crossplane beta validate  checks the XR against its XRD and every
#      composed resource against the agentgateway, rate-limit, and Gateway API CRDs
#
# Usage: AGW_CRDS_DIR=<dir with enterprise agentgateway CRD yaml> test/validate.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CROSSPLANE="${CROSSPLANE:-crossplane}"
GATEWAY_API_VERSION="${GATEWAY_API_VERSION:-v1.4.0}"
WORK="$ROOT/test/.work"
: "${AGW_CRDS_DIR:?set AGW_CRDS_DIR to a directory holding the Enterprise Agentgateway CRDs}"

rm -rf "$WORK" && mkdir -p "$WORK/schemas" "$WORK/out"

cp "$AGW_CRDS_DIR"/*.yaml "$WORK/schemas/"
curl -sfL -o "$WORK/schemas/gateway-api.yaml" \
  "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml"
for d in "$ROOT"/apis/*/; do
  cp "$d/definition.yaml" "$WORK/schemas/$(basename "$d")-xrd.yaml"
done

status=0
for ex in "$ROOT"/examples/*.yaml; do
  kind=$(awk '/^kind:/{print $2; exit}' "$ex")
  comp="$ROOT/apis/$(echo "$kind" | tr '[:upper:]' '[:lower:]')/composition.yaml"
  out="$WORK/out/$(basename "$ex")"
  echo "== $(basename "$ex") ($kind)"
  if ! "$CROSSPLANE" render "$ex" "$comp" "$ROOT/crossplane/functions.yaml" > "$out"; then
    echo "   render FAILED"; status=1; continue
  fi
  grep '^kind:' "$out" | sed 's/^/   rendered /'
  # render echoes the XR with status only; validate the input XR instead.
  yq "select(.kind != \"$kind\")" "$out" > "$out.composed"
  if ! cat "$ex" <(echo ---) "$out.composed" | "$CROSSPLANE" beta validate "$WORK/schemas" - --skip-success-results; then
    echo "   validate FAILED"; status=1
  fi
done
exit $status
