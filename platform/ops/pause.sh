#!/usr/bin/env bash
# Pauses both labs to stop the running costs, keeping everything resume.sh needs to bring
# them back as they were. Run from CloudShell in eu-west-2, from anywhere in this repo:
#   platform/ops/pause.sh
#
# Removed: Lab 02 (EKS, its load balancers, ECR images, the Jenkins volume), Lab 01
# compute, and the shared stack (network and database, after a final database snapshot).
# Kept: the dns and ci stacks, the state bucket, the image signing key (the cluster's
# image policy holds its public key), the GitOps deploy key and the final snapshot.
# Settings resume needs are saved in ~/lab-keep (private to you, kept by CloudShell).
#
# Safe to run again if it stops part-way: each step checks what is already gone.
set -euo pipefail
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

say "0. Checks"
prepare_tools
check_aws
kv_load
find_state_bucket
kv_set STATE_BUCKET "$STATE_BUCKET"
for s in dns ci shared compute eks; do tf_init "$s"; done
in_state dns aws_route53_zone.lab || die "the dns state looks empty; is STATE_BUCKET right?"
whats_running

# The cluster counts as up only when it is ACTIVE. If a stopped run left it DELETING,
# wait for that to finish instead of trying to use it.
cluster_status=$(cluster_status)
case "$cluster_status" in
  DELETING)
    info "The EKS cluster is already being deleted (by the last run). Waiting for that to finish."
    keepalive_note "up to 15 minutes"
    aws eks wait cluster-deleted --name "$CLUSTER"; cluster_status=gone ;;
  CREATING | UPDATING) aws eks wait cluster-active --name "$CLUSTER"; cluster_status=ACTIVE ;;
esac
cluster_up=no
[ "$cluster_status" = ACTIVE ] && cluster_up=yes

# A resume that stopped part-way can leave a cluster, node group or database that AWS has
# but Terraform's state doesn't. Pause can't remove those; resume takes them back.
db_now=$(db_status)
orphans=""
if [ "$cluster_status" != gone ] && ! in_state eks aws_eks_cluster.main; then orphans+=" EKS cluster;"; fi
for ng in main builds; do
  if [ "$cluster_status" != gone ] && ! in_state eks "aws_eks_node_group.$ng" \
    && [ "$(aws_or_missing ResourceNotFoundException eks describe-nodegroup --cluster-name "$CLUSTER" --nodegroup-name "lab02-$ng" --query nodegroup.status --output text)" != missing ]; then
    orphans+=" node group lab02-$ng;"
  fi
done
if [ "$db_now" != gone ] && [ "$db_now" != deleting ] && ! in_state shared aws_db_instance.main; then orphans+=" database;"; fi
[ -z "$orphans" ] || die "a resume stopped part-way and left these outside Terraform's state:$orphans
Run platform/ops/resume.sh again first (it takes them back), then pause."

say "This pause deletes, in order:"
[ "$cluster_up" = yes ] && info "- Lab 02: the Argo CD apps, every Ingress (prod goes offline), Jenkins and its volume, then the eks stack"
info "- Lab 01: the compute stack (load balancers, WAF, servers)"
info "- Shared: the network and the database, after a final snapshot"
info "Terraform also asks before each destroy."
ask_yes "Pause the labs?" || die "nothing changed"

say "1. Recording where things are, so resume can check it got them back"
if v=$(curl -fsS -m 10 "https://$ZONE/api/stats" 2>/dev/null); then kv_set LAB01_STATS "$v"; info "Lab 01 data: $v"; fi
if v=$(curl -fsS -m 10 "https://$ZONE/api/live" 2>/dev/null | jq -r .version); then kv_set LAB01_APP_VERSION "$v"; info "Lab 01 app version: $v"; fi
if v=$(curl -fsS -m 10 "https://k8s.$ZONE/api/stats" 2>/dev/null); then kv_set PROD_STATS "$v"; info "Lab 02 prod data: $v"; fi
v=$(git ls-remote https://github.com/toluadec-dotcom/cybserve-lab-gitops.git refs/heads/main 2>/dev/null | cut -f1 || true)
kv_set GITOPS_COMMIT_AT_PAUSE "$v"; info "GitOps repo main was at $v"

if in_state eks aws_eks_access_entry.admin; then
  v=$(tf eks show -json | jq -r '.values.root_module.resources[] | select(.address=="aws_eks_access_entry.admin") | .values.principal_arn')
  kv_set ADMIN_PRINCIPAL_ARN "$v"; info "Cluster admin: $v"
fi
if v=$(aws kms describe-key --key-id alias/lab02-cosign --query KeyMetadata.KeyId --output text 2>/dev/null); then
  kv_set COSIGN_KEY_ID "$v"; info "Image signing key: $v (kept)"
fi

if [ "$cluster_up" = yes ]; then
  aws eks update-kubeconfig --name "$CLUSTER" --alias lab02 >/dev/null
  if [ "$(kubectl auth can-i '*' '*' --all-namespaces 2>/dev/null)" != yes ] \
    && ! in_state eks aws_eks_access_entry.admin && [ -n "${ADMIN_PRINCIPAL_ARN:-}" ]; then
    # A stopped eks destroy can remove the admin access entry and leave the cluster up.
    info "Your cluster admin access was removed by a stopped run. Putting it back for the clean-up."
    tf eks apply -var "admin_principal_arn=$ADMIN_PRINCIPAL_ARN" \
      -target=aws_eks_access_entry.admin -target=aws_eks_access_policy_association.admin
  fi
  [ "$(kubectl auth can-i '*' '*' --all-namespaces 2>/dev/null)" = yes ] \
    || die "kubectl can't act as cluster admin. Sign in to CloudShell as ${ADMIN_PRINCIPAL_ARN:-the cluster admin}."
  if [ ! -s "$KEEP_DIR/gitops-deploy-key" ]; then
    if kubectl -n jenkins get secret gitops-deploy-key >/dev/null 2>&1; then
      (umask 077 && kubectl -n jenkins get secret gitops-deploy-key -o jsonpath='{.data.privateKey}' \
        | base64 -d >"$KEEP_DIR/gitops-deploy-key.tmp")
      ssh-keygen -y -f "$KEEP_DIR/gitops-deploy-key.tmp" >/dev/null || die "the deploy key in the cluster isn't a valid private key"
      mv "$KEEP_DIR/gitops-deploy-key.tmp" "$KEEP_DIR/gitops-deploy-key"
      info "GitOps deploy key saved in $KEEP_DIR/gitops-deploy-key (private, readable only by you)"
    fi
  fi
fi
[ -s "$KEEP_DIR/gitops-deploy-key" ] || warn "No GitOps deploy key saved. Resume will need a new one (see platform/ops/README.md)."

say "2. Lab 02: remove what Kubernetes created in AWS, before the cluster goes"
# The load balancer controller made the ALBs, external-dns made the DNS records and the
# EBS CSI driver made Jenkins' volume. Terraform doesn't know about any of them. If the
# cluster went first they'd be left behind: the ALBs keep costing money and their
# security groups stop the VPC being deleted.
if [ "$cluster_up" = yes ]; then
  # Argo CD first, or self-heal would put the prod Ingress straight back.
  if kubectl get crd applications.argoproj.io >/dev/null 2>&1; then
    kubectl -n argocd delete application lab-dev lab-prod --ignore-not-found --wait=true --timeout=5m
  fi
  kubectl delete ingress --all -A --wait=true --timeout=10m
  albs_gone() { [ -z "$(aws elbv2 describe-load-balancers --query "LoadBalancers[?starts_with(LoadBalancerName,'k8s-')].LoadBalancerArn" --output text)" ]; }
  tgs_gone() { [ -z "$(aws elbv2 describe-target-groups --query "TargetGroups[?starts_with(TargetGroupName,'k8s-')].TargetGroupArn" --output text)" ]; }
  wait_for 600 "the Lab 02 load balancers to be deleted" albs_gone || die "Lab 02 load balancers still exist; check the aws-load-balancer-controller logs in kube-system"
  wait_for 300 "the Lab 02 target groups to be deleted" tgs_gone || warn "Lab 02 target groups remain; delete them in EC2 > Target groups (names start k8s-)"
  zone_id=$(tf dns output -raw zone_id)
  records_gone() {
    [ -z "$(aws route53 list-resource-record-sets --hosted-zone-id "$zone_id" \
      --query "ResourceRecordSets[?Name=='jenkins.$ZONE.' || Name=='argocd.$ZONE.' || Name=='k8s.$ZONE.'].Name" --output text)" ]
  }
  wait_for 300 "external-dns to remove the Lab 02 DNS names" records_gone \
    || warn "Some Lab 02 DNS names remain. Harmless: on resume, external-dns takes them over and updates them."
  vols=$(kubectl get pv -o jsonpath='{range .items[*]}{.spec.csi.volumeHandle}{" "}{end}')
  kubectl -n jenkins delete statefulset --all --wait=true --timeout=5m
  kubectl delete pvc --all -A --wait=true --timeout=10m
  vols_gone() { local v; for v in $vols; do aws ec2 describe-volumes --volume-ids "$v" >/dev/null 2>&1 && return 1; done; return 0; }
  wait_for 600 "the Jenkins volume to be deleted" vols_gone || warn "EBS volume(s) $vols still exist; delete them in EC2 > Volumes once 'available'"
else
  info "No EKS cluster running; nothing to do here."
fi

say "3. Lab 02: destroy the eks stack (keeping the image signing key)"
# The cluster's image policy (platform/k8s/image-policy.yaml) trusts this key's public
# half. A new key would mean editing the policy, so the key and its alias are taken out
# of Terraform's state here and put back by resume.sh. Keeping it costs $1 a month.
for r in aws_kms_alias.cosign aws_kms_key.cosign; do
  if in_state eks "$r"; then tf eks state rm "$r" >/dev/null; info "kept $r out of the destroy"; fi
done
if ! stack_empty eks; then
  [ -n "${ADMIN_PRINCIPAL_ARN:-}" ] || die "ADMIN_PRINCIPAL_ARN unknown; run again with ADMIN_PRINCIPAL_ARN=<your IAM role or user ARN>"
  keepalive_note "15 to 20 minutes"
  tf eks destroy -var "admin_principal_arn=$ADMIN_PRINCIPAL_ARN"
else
  info "eks stack already empty."
fi
# Security groups the load balancer controller made, if any survived, would block the VPC.
vpc_id=$(tf shared output -raw vpc_id 2>/dev/null || true)
if [ -n "$vpc_id" ]; then
  sgs=$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc_id" Name=tag:elbv2.k8s.aws/cluster,Values=lab02 \
    --query 'SecurityGroups[].GroupId' --output text)
  if [ -n "$sgs" ]; then
    warn "Load balancer controller security groups left behind: $sgs"
    if ask_yes "Delete them (they belong to the deleted cluster)?"; then
      for g in $sgs; do aws ec2 delete-security-group --group-id "$g"; done
    fi
  fi
fi

say "4. Lab 01: destroy the compute stack"
if ! stack_empty compute; then
  keepalive_note "5 to 10 minutes"
  tf compute destroy
else
  info "compute stack already empty."
fi

say "5. Shared: snapshot the database, then destroy the network and database"
# Decide from what AWS says, not from the state: if a run stopped while RDS was deleting,
# the state still lists the database, and an apply would try to create a new, empty one.
db_status=$(db_status)
if [ "$db_status" = deleting ]; then
  info "The database is already being deleted (by the last run). Waiting for that to finish."
  keepalive_note "up to 20 minutes"
  aws rds wait db-instance-deleted --db-instance-identifier "$DB_ID"
  db_status=gone
fi
if [ "$db_status" != gone ]; then
  [ "$db_status" = available ] || die "the database is '$db_status'. Wait until it shows 'available' in RDS, then run again."
  in_state shared aws_db_instance.main || die "database $DB_ID exists but isn't in the shared state; stop and check before deleting anything"
  snap="lab01-mysql-pause-$(date -u +%Y%m%d-%H%M)"
  ! aws rds describe-db-snapshots --db-snapshot-identifier "$snap" >/dev/null 2>&1 || die "snapshot $snap already exists"
  kv_set SNAPSHOT "$snap"
  info "Final snapshot will be: $snap"
  info "First, an apply that only turns off deletion protection and records the snapshot name."
  info "Terraform uses the settings saved in state when it destroys, so this has to come first."
  tf shared apply -target=aws_db_instance.main -var db_deletion_protection=false -var "final_snapshot_identifier=$snap"
  keepalive_note "15 to 25 minutes (RDS takes the snapshot while it deletes)"
  tf shared destroy -var db_deletion_protection=false -var "final_snapshot_identifier=$snap"
elif ! stack_empty shared; then
  info "Database already gone; destroying the rest of the shared stack."
  tf shared destroy -var db_deletion_protection=false
else
  info "shared stack already empty."
fi

say "6. Checking the snapshot"
kv_load
[ -n "${SNAPSHOT:-}" ] || die "no snapshot name saved; look in RDS > Snapshots > Manual"
aws rds wait db-snapshot-available --db-snapshot-identifier "$SNAPSHOT" \
  || die "snapshot $SNAPSHOT is not available; check RDS > Snapshots before anything else"
info "$SNAPSHOT is available. Resume restores the database from it."
kv_set PAUSED_AT "$(date -u +%Y-%m-%dT%H:%MZ)"

whats_running
lab_leftovers >"$KEEP_DIR/.leftovers"
left=$(cat "$KEEP_DIR/.leftovers"); rm -f "$KEEP_DIR/.leftovers"
[ -z "$left" ] || die "NOT fully paused. Still running:
$left
Run platform/ops/pause.sh again; if it stays, see 'If it stops part-way' in platform/ops/README.md."
say "Paused. Settings for resume are in $KEEP_ENV"
info "Kept: dns and ci stacks, state bucket, image signing key, deploy key, $SNAPSHOT."
info "Check Billing and Cost Management > Bills tomorrow: charges show up there a few hours late."
