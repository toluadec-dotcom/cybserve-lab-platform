#!/usr/bin/env bash
# Lets a new home IP address reach Jenkins and Argo CD: runs the Lab 02 bootstrap again
# with the new address. Changes only the admin load balancer's allowed address (the
# rest of the bootstrap finds nothing to change).
#   ADMIN_CIDR=<new address>/32 platform/ops/admin-ip.sh
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

[[ "${ADMIN_CIDR:-}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/32$ ]] \
  || die "set ADMIN_CIDR to your address with /32 (open https://checkip.amazonaws.com in the browser you'll use)"
prepare_tools helm
check_aws
kv_load
find_state_bucket
tf_init eks
GITOPS_DIR=${GITOPS_DIR:-$HOME/lab-work/cybserve-lab-gitops}
[ -d "$GITOPS_DIR/.git" ] || git clone -q https://github.com/toluadec-dotcom/cybserve-lab-gitops.git "$GITOPS_DIR"
git -C "$GITOPS_DIR" pull -q --ff-only origin main || die "couldn't update $GITOPS_DIR from GitHub"
ADMIN_CIDR="$ADMIN_CIDR" GITOPS_DIR="$GITOPS_DIR" "$REPO_ROOT/platform/k8s/bootstrap.sh"
info "Jenkins and Argo CD now accept $ADMIN_CIDR."
