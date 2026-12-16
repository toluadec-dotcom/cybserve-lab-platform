#!/usr/bin/env bash
# Brings the labs back after pause.sh: the network, the database restored from the pause
# snapshot, Lab 01, then Lab 02 with the same image signing key. Run from CloudShell in
# eu-west-2, from anywhere in this repo:
#   ADMIN_CIDR=<your home IP>/32 platform/ops/resume.sh               # both labs
#   ADMIN_CIDR=<your home IP>/32 platform/ops/resume.sh --lab01-only  # stop after Lab 01
# ADMIN_CIDR is the address of the computer whose browser will open Jenkins and Argo CD
# (open https://checkip.amazonaws.com in that browser). It is not CloudShell's address.
#
# Safe to run again if it stops part-way, and to run again without --lab01-only later to
# add Lab 02: stacks already applied show no changes, and resources a stopped run created
# but didn't record are taken back into the state instead of being made twice.
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

lab01_only=no
case "${1:-}" in
  "") ;;
  --lab01-only) lab01_only=yes ;;
  *) die "unknown option $1 (the only option is --lab01-only)" ;;
esac

say "0. Checks"
if [ "$lab01_only" = no ]; then
  [[ "${ADMIN_CIDR:-}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/32$ ]] \
    || die "set ADMIN_CIDR to your home IP with /32, for example ADMIN_CIDR=203.0.113.10/32 (open https://checkip.amazonaws.com in the browser you'll use)"
fi
prepare_tools helm
check_aws
kv_load
find_state_bucket
for s in dns ci shared compute eks; do tf_init "$s"; done
in_state dns aws_route53_zone.lab || die "the dns state looks empty; is STATE_BUCKET right?"
in_state ci aws_iam_policy.boundary || die "the ci state looks empty; the server roles need its permissions boundary"
# Checked now rather than an hour in, after Lab 01 is already up and billing.
[ "$lab01_only" = yes ] || [ -s "$KEEP_DIR/gitops-deploy-key" ] \
  || die "no GitOps deploy key in $KEEP_DIR (see 'No deploy key' in platform/ops/README.md)"

# The snapshot to restore: the one pause.sh recorded, or the newest pause snapshot
# (drill snapshots are left out).
if [ -z "${SNAPSHOT:-}" ]; then
  # shellcheck disable=SC2016  # backticks are JMESPath literals, not shell
  SNAPSHOT=$(aws rds describe-db-snapshots --db-instance-identifier "$DB_ID" --snapshot-type manual \
    --query 'reverse(sort_by(DBSnapshots[?Status==`available` && (starts_with(DBSnapshotIdentifier,`lab01-mysql-pause-`) || DBSnapshotIdentifier==`lab01-mysql-final`)], &SnapshotCreateTime))[0].DBSnapshotIdentifier' --output text)
  [ "$SNAPSHOT" != None ] || SNAPSHOT=""
  # shellcheck disable=SC2016
  pending=$(aws rds describe-db-snapshots --db-instance-identifier "$DB_ID" --snapshot-type manual \
    --query 'DBSnapshots[?Status!=`available` && starts_with(DBSnapshotIdentifier,`lab01-mysql-pause-`)].DBSnapshotIdentifier' --output text)
  [ -z "$pending" ] || die "pause snapshot $pending isn't finished yet; wait until it shows 'available' in RDS > Snapshots, then run again"
fi

# Who runs kubectl: the access entry must name an IAM role or user, not a session.
caller_name=""
case "$CALLER_ARN" in
  arn:aws:sts::*:assumed-role/*) r=${CALLER_ARN#*:assumed-role/}; caller_name=${r%%/*} ;;
  arn:aws:iam::*:user/*) caller_name=${CALLER_ARN##*/} ;;
esac
if [ -z "${ADMIN_PRINCIPAL_ARN:-}" ]; then
  case "$CALLER_ARN" in
    arn:aws:sts::*:assumed-role/*) ADMIN_PRINCIPAL_ARN=$(aws iam get-role --role-name "$caller_name" --query Role.Arn --output text) ;;
    arn:aws:iam::*:user/*) ADMIN_PRINCIPAL_ARN=$CALLER_ARN ;;
    *) die "can't work out an IAM role or user from $CALLER_ARN; run again with ADMIN_PRINCIPAL_ARN=<ARN>" ;;
  esac
fi
[ "$caller_name" = "${ADMIN_PRINCIPAL_ARN##*/}" ] \
  || warn "You are signed in as $CALLER_ARN, but the cluster admin will be $ADMIN_PRINCIPAL_ARN. kubectl steps will fail unless that is you."

whats_running
info "Database snapshot to restore: ${SNAPSHOT:-none found}"
info "Cluster admin: $ADMIN_PRINCIPAL_ARN"
[ "$lab01_only" = yes ] && info "Bringing back Lab 01 only."
info "Running cost once it's all up: about \$0.90 an hour (about \$21 a day). Lab 01 alone:"
info "about \$0.45 an hour. Pause again with platform/ops/pause.sh when you stop for the day."
ask_yes "Start the rebuild?" || die "nothing changed"

say "1. Shared: the network, and the database restored from the snapshot"
db_status=$(db_status)
[ "$db_status" != deleting ] || die "the database is still being deleted by a pause. Run platform/ops/pause.sh to finish the pause, then resume."
if [ "$db_status" != gone ] && ! in_state shared aws_db_instance.main; then
  # A stopped run asked RDS for the restore but never recorded the database.
  info "The database exists but isn't in the state (a previous run stopped part-way). Taking it back."
  keepalive_note "up to 30 minutes"
  aws rds wait db-instance-available --db-instance-identifier "$DB_ID"
  tf shared import -var "restore_snapshot_identifier=${SNAPSHOT:-unused}" aws_db_instance.main "$DB_ID"
elif [ "$db_status" = gone ]; then
  [ -n "$SNAPSHOT" ] || die "no snapshot to restore from. Look in RDS > Snapshots > Manual and run again with SNAPSHOT=<name>"
  [ "$(aws rds describe-db-snapshots --db-snapshot-identifier "$SNAPSHOT" --query 'DBSnapshots[0].Status' --output text)" = available ] \
    || die "snapshot $SNAPSHOT is not available"
fi
keepalive_note "25 to 40 minutes (restoring a Multi-AZ database is the slow part)"
# restore_snapshot_identifier only matters when the database is created; the stack
# ignores it afterwards, so passing it on a re-run can't replace the database.
tf shared apply -var "restore_snapshot_identifier=${SNAPSHOT:-unused}"
aws rds wait db-instance-available --db-instance-identifier "$DB_ID"
[ -n "$(tf shared output -raw db_secret_arn)" ] || die "the database has no managed secret; check the shared apply output"

say "2. Lab 01: the compute stack"
args=(-var "permissions_boundary_arn=$(tf ci output -raw boundary_arn)")
case "${LAB01_APP_VERSION:-}" in "" | null) ;; *) args+=(-var "app_version=$LAB01_APP_VERSION") ;; esac
keepalive_note "5 to 10 minutes"
tf compute apply "${args[@]}"
lab01_ready() { [ "$(curl -s -o /dev/null -w '%{http_code}' -m 10 "https://$ZONE/api/ready")" = 200 ]; }
wait_for 900 "Lab 01 to answer https://$ZONE/api/ready (servers install packages at boot)" lab01_ready \
  || die "Lab 01 isn't ready after 15 minutes. Check EC2 > Target groups > lab01-web and lab01-app."
now=$(curl -fsS -m 10 "https://$ZONE/api/stats")
info "Lab 01 data now:          $now"
info "Lab 01 data before pause: ${LAB01_STATS:-not recorded}"
[ -z "${LAB01_STATS:-}" ] || [ "$now" = "$LAB01_STATS" ] || warn "Lab 01 data differs from before the pause. Check before you go on."

if [ "$lab01_only" = yes ]; then
  kv_set RESUMED_AT "$(date -u +%Y-%m-%dT%H:%MZ) (Lab 01 only)"
  whats_running
  say "Lab 01 is back at https://$ZONE"
  info "To add Lab 02 later: ADMIN_CIDR=<your IP>/32 platform/ops/resume.sh"
  exit 0
fi

say "3. Lab 02: the eks stack, with the kept image signing key"
# Options must come before an import's address and ID, so -var goes straight after the command.
tfeks() { local cmd=$1; shift; tf eks "$cmd" -var "admin_principal_arn=$ADMIN_PRINCIPAL_ARN" "$@"; }
key_id=${COSIGN_KEY_ID:-}
if [ -z "$key_id" ]; then
  key_id=$(aws_or_missing NotFoundException kms describe-key --key-id alias/lab02-cosign --query KeyMetadata.KeyId --output text)
  [ "$key_id" != missing ] || key_id=""
fi
if [ -n "$key_id" ] && ! in_state eks aws_kms_key.cosign; then
  key_state=$(aws_or_missing NotFoundException kms describe-key --key-id "$key_id" --query KeyMetadata.KeyState --output text)
  case "$key_state" in
    missing) key_id="" ;;
    Enabled) ;;
    PendingDeletion)
      ask_yes "The signing key $key_id is scheduled for deletion. Cancel that and keep using it?" || die "stopped"
      aws kms cancel-key-deletion --key-id "$key_id" >/dev/null
      aws kms enable-key --key-id "$key_id" ;;
    Disabled) aws kms enable-key --key-id "$key_id" ;;
    *) die "signing key $key_id is $key_state" ;;
  esac
  [ -z "$key_id" ] || tfeks import aws_kms_key.cosign "$key_id"
fi
# The alias is taken back only when it points at the kept key; otherwise the apply makes it.
if [ -n "$key_id" ] && ! in_state eks aws_kms_alias.cosign; then
  alias_target=$(aws_or_missing NotFoundException kms describe-key --key-id alias/lab02-cosign --query KeyMetadata.KeyId --output text)
  if [ "$alias_target" = "$key_id" ]; then tfeks import aws_kms_alias.cosign alias/lab02-cosign
  elif [ "$alias_target" != missing ]; then die "alias/lab02-cosign points at $alias_target, not the kept key $key_id; check KMS before going on"
  fi
fi
[ -n "$key_id" ] || warn "No signing key found. Terraform will make a new one; see the public key check after the apply."

# Take back anything a stopped run created but didn't record, instead of failing on
# "already exists".
if [ "$(cluster_status)" != gone ] && ! in_state eks aws_eks_cluster.main; then
  aws eks wait cluster-active --name "$CLUSTER"; tfeks import aws_eks_cluster.main "$CLUSTER"
fi
for ng in main builds; do
  if aws eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "lab02-$ng" >/dev/null 2>&1 \
    && ! in_state eks "aws_eks_node_group.$ng"; then
    aws eks wait nodegroup-active --cluster-name "$CLUSTER" --nodegroup-name "lab02-$ng"
    tfeks import "aws_eks_node_group.$ng" "$CLUSTER:lab02-$ng"
  fi
done
lg=/aws/eks/lab02/cluster
if [ "$(aws logs describe-log-groups --log-group-name-prefix "$lg" --query "length(logGroups[?logGroupName=='$lg'])" --output text)" = 1 ] \
  && ! in_state eks aws_cloudwatch_log_group.cluster; then
  tfeks import aws_cloudwatch_log_group.cluster "$lg"
fi
if aws ecr describe-repositories --repository-names lab02/app >/dev/null 2>&1 && ! in_state eks aws_ecr_repository.app; then
  tfeks import aws_ecr_repository.app lab02/app
fi

keepalive_note "20 to 25 minutes"
tfeks apply

# The cluster only admits images signed by this key. Its public half is written into
# platform/k8s/image-policy.yaml, so the two must match.
kms_pub=$(aws kms get-public-key --key-id alias/lab02-cosign --query PublicKey --output text)
policy_pub=$(sed -n '/BEGIN PUBLIC KEY/,/END PUBLIC KEY/p' "$REPO_ROOT/platform/k8s/image-policy.yaml" | grep -v 'PUBLIC KEY' | tr -d ' \n')
[ "$kms_pub" = "$policy_pub" ] || die "the signing key's public half doesn't match platform/k8s/image-policy.yaml. Put this key in the policy by pull request, then run again:
$(printf -- '-----BEGIN PUBLIC KEY-----\n%s\n-----END PUBLIC KEY-----' "$(echo "$kms_pub" | fold -w 64)")"
info "Signing key matches the cluster's image policy."
# The key policy lets only the build pods' role sign. That role was deleted at pause and
# made again; IAM gives a new role a new internal ID, and KMS shows a deleted role by its
# old ID. The apply above rewrites the policy with the role's ARN; check it did, or
# build 1 would fail at the signing stage.
key_id=$(aws kms describe-key --key-id alias/lab02-cosign --query KeyMetadata.KeyId --output text)
builder_arn="arn:aws:iam::$ACCOUNT_ID:role/lab02-ci-builder"
aws kms get-key-policy --key-id "$key_id" --policy-name default --query Policy --output text | grep -F "\"$builder_arn\"" >/dev/null \
  || die "the signing key's policy doesn't name $builder_arn yet. Run resume again: the eks apply rewrites it."
info "Signing key policy names the build pods' role."

say "4. Lab 02: check the dev and prod databases are there"
(cd "$REPO_ROOT" && platform/k8s/create-env-databases.sh)

say "5. GitOps repo: new IDs, and the release records reset"
GITOPS_DIR=${GITOPS_DIR:-$HOME/lab-work/cybserve-lab-gitops}
if [ ! -d "$GITOPS_DIR/.git" ]; then
  mkdir -p "$(dirname "$GITOPS_DIR")"
  git clone -q https://github.com/toluadec-dotcom/cybserve-lab-gitops.git "$GITOPS_DIR"
fi
[ -z "$(git -C "$GITOPS_DIR" status --porcelain)" ] || die "$GITOPS_DIR has local changes; commit or discard them first"
git -C "$GITOPS_DIR" checkout -q main
git -C "$GITOPS_DIR" pull -q --ff-only origin main \
  || die "your GitOps clone ($GITOPS_DIR) and GitHub have both changed; sort that out in the clone, then run again"
tmp=$(mktemp -d)
for e in dev prod; do
  (cd "$REPO_ROOT" && platform/k8s/env-values.sh "$e") >"$tmp/$e.yaml"
  cp "$tmp/$e.yaml" "$GITOPS_DIR/envs/$e/values.yaml"
done
rm -rf "$tmp"
# After a pause the image registry is new and empty, so the digests in image.yaml no
# longer exist, and Jenkins numbers its builds from 1 again. The GitOps step refuses to
# move an environment "back" to a lower build number, so those files have to go; the
# next pipeline run writes them again (LAB02.md, known limits). A file whose image is in
# the registry is a live release (for example on a second run of resume, after build 1),
# so it stays.
for e in dev prod; do
  f="$GITOPS_DIR/envs/$e/image.yaml"
  [ -f "$f" ] || continue
  digest=$(sed -n 's/^  digest: "\(sha256:[0-9a-f]*\)".*/\1/p' "$f")
  found=missing
  if [ -n "$digest" ]; then
    found=$(aws_or_missing 'ImageNotFoundException\|RepositoryNotFoundException' ecr describe-images \
      --repository-name lab02/app --image-ids "imageDigest=$digest" --query 'imageDetails[0].imageDigest' --output text)
  fi
  if [ "$found" != missing ]; then
    info "envs/$e/image.yaml names an image that is in the registry; keeping it."
  else
    git -C "$GITOPS_DIR" rm -q "envs/$e/image.yaml"
  fi
done
git -C "$GITOPS_DIR" add envs/dev/values.yaml envs/prod/values.yaml
if git -C "$GITOPS_DIR" diff --cached --quiet; then
  info "No new changes for the GitOps repo."
else
  git -C "$GITOPS_DIR" --no-pager diff --cached --stat
  git -C "$GITOPS_DIR" --no-pager diff --cached -- envs/dev/values.yaml envs/prod/values.yaml
  info "values.yaml: the rebuilt database secret, certificate, subnets and web ACL have new IDs."
  info "image.yaml: removed where its image is no longer in the registry; build 1 writes it again."
  if ! ask_yes "Commit this in your GitOps clone ($GITOPS_DIR)?"; then
    git -C "$GITOPS_DIR" reset -q --hard HEAD   # leave the clone clean for the next run
    die "not committed; nothing else changed"
  fi
  name=$(git -C "$GITOPS_DIR" config user.name || echo "Tolu Adekunle")
  email=$(git -C "$GITOPS_DIR" config user.email || echo "232123784+toluadec-dotcom@users.noreply.github.com")
  git -C "$GITOPS_DIR" -c "user.name=$name" -c "user.email=$email" commit -q \
    -m "Resume after pause: new infrastructure IDs, release records reset" \
    -m "The platform was rebuilt from Terraform after a pause (platform/ops/resume.sh in cybserve-lab-platform).
values.yaml: the database secret, certificate, subnets and web ACL have new IDs, printed from Terraform outputs by platform/k8s/env-values.sh.
image.yaml removed where its image is no longer in the registry: the registry was rebuilt empty, and Jenkins numbers builds from 1 again. The next pipeline run writes it."
fi
# Push whatever is ahead of GitHub, including a commit a failed push left behind.
git -C "$GITOPS_DIR" fetch -q origin main
if [ "$(git -C "$GITOPS_DIR" rev-list --count origin/main..HEAD)" -gt 0 ]; then
  git -C "$GITOPS_DIR" --no-pager log --oneline origin/main..HEAD
  info "This push uses the GitOps deploy key, because CloudShell has no GitHub sign-in."
  ask_yes "Push this to the GitOps repo's main branch?" || die "not pushed; run resume again when you're ready"
  ssh_cmd="ssh -i $KEEP_DIR/gitops-deploy-key -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$OPS_DIR/github_known_hosts"
  GIT_SSH_COMMAND="$ssh_cmd" git -C "$GITOPS_DIR" push -q git@github.com:toluadec-dotcom/cybserve-lab-gitops.git HEAD:main \
    || GIT_SSH_COMMAND="$ssh_cmd -p 443" git -C "$GITOPS_DIR" push -q ssh://git@ssh.github.com:443/toluadec-dotcom/cybserve-lab-gitops.git HEAD:main \
    || die "push to the GitOps repo failed. Run resume again to retry; the commit stays in $GITOPS_DIR."
  git -C "$GITOPS_DIR" fetch -q origin main
  info "Pushed."
fi

say "6. Lab 02: platform services (load balancer controller, external-dns, Argo CD, Jenkins, Kyverno)"
aws eks update-kubeconfig --name "$CLUSTER" --alias lab02 >/dev/null
[ "$(kubectl auth can-i '*' '*' --all-namespaces 2>/dev/null)" = yes ] \
  || die "kubectl can't act as cluster admin. Sign in to CloudShell as $ADMIN_PRINCIPAL_ARN."
kubectl get ns jenkins >/dev/null 2>&1 || kubectl create ns jenkins >/dev/null
kubectl -n jenkins create secret generic gitops-deploy-key \
  --from-file=privateKey="$KEEP_DIR/gitops-deploy-key" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
keepalive_note "15 to 25 minutes"
ADMIN_CIDR="$ADMIN_CIDR" GITOPS_DIR="$GITOPS_DIR" "$REPO_ROOT/platform/k8s/bootstrap.sh"

say "7. First pipeline run"
# A Jenkins job with no builds yet starts one at its first poll (within 2 minutes).
build_started() {
  local pods
  pods=$(kubectl -n jenkins get pods --no-headers -o custom-columns=NAME:.metadata.name 2>/dev/null || true)
  [ -n "${pods//jenkins-0/}" ] && [ -n "$(tr -d '[:space:]' <<<"${pods//jenkins-0/}")" ]
}
if wait_for 420 "Jenkins to start build #1" build_started; then
  info "Build #1 is running."
else
  warn "No build pod yet. Open Jenkins, then lab-app > Build Now."
fi
kv_set RESUMED_AT "$(date -u +%Y-%m-%dT%H:%MZ)"
whats_running
say "Rebuilt. What's left is yours to do in the browser:"
info "1. Jenkins: https://jenkins.$ZONE  (user admin; password:"
info "   kubectl -n jenkins get secret jenkins -o jsonpath='{.data.jenkins-admin-password}' | base64 -d; echo )"
info "2. Open lab-app, build #1. It scans, builds, signs, deploys to dev and runs k6 (about 15 minutes)."
info "3. At 'Approve prod', click Promote. Then it checks the signature and releases to prod."
info "4. Argo CD: https://argocd.$ZONE  (user admin; password:"
info "   kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo )"
info "5. When prod has released, run platform/ops/check.sh to compare the data with before the pause."
