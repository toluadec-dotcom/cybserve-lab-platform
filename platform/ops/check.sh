#!/usr/bin/env bash
# Compares the labs' data with what pause.sh recorded, shows what Argo CD and the app
# pods report, and lists everything in the region that costs money. Changes nothing in
# AWS (it does update your kubeconfig so kubectl can reach the cluster).
#   platform/ops/check.sh
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

for c in aws curl jq; do need_cmd "$c"; done
check_aws
kv_load

compare() {
  local name=$1 url=$2 before=$3 now
  now=$(curl -fsS -m 10 "$url" 2>/dev/null || echo "not answering")
  printf '    %-14s now: %s\n' "$name" "$now"
  printf '    %-14s before pause: %s\n' "" "${before:-not recorded}"
  if [ -n "$before" ] && [ "$now" != "$before" ]; then info "  (different)"; fi
}
say "Data compared with before the pause (${PAUSED_AT:-pause time not recorded})"
compare "Lab 01" "https://$ZONE/api/stats" "${LAB01_STATS:-}"
compare "Lab 02 prod" "https://k8s.$ZONE/api/stats" "${PROD_STATS:-}"

if aws eks describe-cluster --name "$CLUSTER" >/dev/null 2>&1 && command -v kubectl >/dev/null; then
  aws eks update-kubeconfig --name "$CLUSTER" --alias lab02 >/dev/null
  say "Argo CD applications"
  kubectl -n argocd get applications 2>/dev/null || info "none"
  say "App pods and the build each one runs"
  kubectl get pods -n lab-dev -L app.kubernetes.io/version 2>/dev/null || true
  kubectl get pods -n lab-prod -L app.kubernetes.io/version 2>/dev/null || true
fi
whats_running
