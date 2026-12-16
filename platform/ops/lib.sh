# Shared helpers for pause.sh, resume.sh and check.sh. Sourced, not run on its own.
# shellcheck shell=bash
# Variables here are used by the scripts that source this file.
# shellcheck disable=SC2034

REGION=eu-west-2
EXPECTED_ACCOUNT=226031876177
TF_VERSION=1.17.3          # the version the GitHub workflows pin
HELM_VERSION=v3.22.2
OPS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$OPS_DIR/../.." && pwd)
KEEP_DIR=${KEEP_DIR:-$HOME/lab-keep}
KEEP_ENV=$KEEP_DIR/lab.env
TOOLS_DIR=$HOME/.local/lab-tools/bin
DB_ID=lab01-mysql
CLUSTER=lab02
ZONE=lab.cybserve.co.uk

# A failure inside $(...) stops the script too, not just the substitution.
shopt -s inherit_errexit

export PATH="$TOOLS_DIR:$PATH"
export AWS_REGION=$REGION AWS_DEFAULT_REGION=$REGION AWS_PAGER=""
# The AWS provider is about 780 MB and CloudShell's home folder holds 1 GB, so the
# provider cache lives in /tmp. CloudShell clears /tmp when a session ends; init
# downloads the provider again next time.
export TF_PLUGIN_CACHE_DIR=${TF_PLUGIN_CACHE_DIR:-/tmp/tf-plugin-cache}
mkdir -p "$TF_PLUGIN_CACHE_DIR" "$TOOLS_DIR"

say()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\n!!  %s\n' "$*" >&2; }
die()  { printf '\nSTOPPED: %s\n' "$*" >&2; exit 1; }

# Only the word "yes" goes ahead. A stray Enter (for example from keeping CloudShell
# awake) answers "no", so the worst a stray key can do is stop the script.
ask_yes() {
  local reply
  read -r -p "    $1 Type yes to go ahead: " reply
  [ "$reply" = yes ]
}

keepalive_note() {
  info "This can take $1. CloudShell ends the session after 20 to 30 minutes with no"
  info "keyboard or mouse input, even while this runs. Left-click inside this terminal"
  info "every 10 minutes or so. A click, not a key: a key could answer the next question."
}

# ---------------------------------------------------------------- saved settings
# KEY=value lines, written with printf %q so any value reads back exactly.
kv_set() {
  mkdir -p "$KEEP_DIR" && chmod 700 "$KEEP_DIR"
  touch "$KEEP_ENV" && chmod 600 "$KEEP_ENV"
  local tmp; tmp=$(mktemp "$KEEP_DIR/.lab.env.XXXXXX")
  grep -v "^$1=" "$KEEP_ENV" >"$tmp" || true
  printf '%s=%q\n' "$1" "$2" >>"$tmp"
  mv "$tmp" "$KEEP_ENV"
  printf -v "$1" '%s' "$2"   # and set it in this run too
}

# A value you type on the command line (SNAPSHOT=... platform/ops/resume.sh) wins over
# the saved one.
kv_load() {
  [ -f "$KEEP_ENV" ] || return 0
  local line key
  while IFS= read -r line; do
    key=${line%%=*}
    [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || continue
    [ -n "${!key:-}" ] || eval "$line"
  done <"$KEEP_ENV"
}

# ---------------------------------------------------------------- tools
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "missing tool: $1"; }

cpu_arch() {
  case "$(uname -m)" in
    x86_64) echo amd64 ;;
    aarch64 | arm64) echo arm64 ;;
    *) die "unknown CPU type $(uname -m)" ;;
  esac
}

# Terraform must match the version that wrote the state; an older one refuses to read it.
install_terraform() {
  local arch tmp base
  arch=$(cpu_arch); tmp=$(mktemp -d)
  base="https://releases.hashicorp.com/terraform/$TF_VERSION"
  info "Installing Terraform $TF_VERSION into $TOOLS_DIR"
  curl -fsSL -o "$tmp/terraform_${TF_VERSION}_linux_${arch}.zip" "$base/terraform_${TF_VERSION}_linux_${arch}.zip"
  curl -fsSL -o "$tmp/SUMS" "$base/terraform_${TF_VERSION}_SHA256SUMS"
  (cd "$tmp" && grep " terraform_${TF_VERSION}_linux_${arch}.zip\$" SUMS | sha256sum -c - >/dev/null) \
    || die "the Terraform download did not match its checksum"
  unzip -oq "$tmp/terraform_${TF_VERSION}_linux_${arch}.zip" terraform -d "$TOOLS_DIR"
  rm -rf "$tmp"
}

install_helm() {
  local arch tmp file
  arch=$(cpu_arch); tmp=$(mktemp -d); file="helm-${HELM_VERSION}-linux-${arch}.tar.gz"
  info "Installing Helm $HELM_VERSION into $TOOLS_DIR"
  curl -fsSL -o "$tmp/$file" "https://get.helm.sh/$file"
  curl -fsSL -o "$tmp/$file.sha256sum" "https://get.helm.sh/$file.sha256sum"
  (cd "$tmp" && echo "$(cut -d' ' -f1 "$file.sha256sum")  $file" | sha256sum -c - >/dev/null) \
    || die "the Helm download did not match its checksum"
  tar -xzf "$tmp/$file" -C "$tmp" "linux-${arch}/helm"
  install -m 0755 "$tmp/linux-${arch}/helm" "$TOOLS_DIR/helm"
  rm -rf "$tmp"
}

# prepare_tools [helm]: checks the basics, installs Terraform (and Helm and envsubst if
# asked) when missing. CloudShell keeps only the home folder between sessions, so
# anything installed with dnf has to be installed again each session.
prepare_tools() {
  local c
  for c in aws curl jq git python3 unzip tar sha256sum kubectl ssh ssh-keygen base64; do need_cmd "$c"; done
  if [ "$(terraform version -json 2>/dev/null | jq -r .terraform_version 2>/dev/null)" != "$TF_VERSION" ]; then
    install_terraform
  fi
  [ "$(terraform version -json | jq -r .terraform_version)" = "$TF_VERSION" ] \
    || die "terraform on the PATH is not $TF_VERSION; check: which -a terraform"
  if [ "${1:-}" = helm ]; then
    command -v helm >/dev/null 2>&1 || install_helm
    if ! command -v envsubst >/dev/null 2>&1; then
      info "Installing envsubst (gettext) for this session"
      sudo dnf install -y -q gettext >/dev/null || die "could not install gettext (envsubst)"
    fi
  fi
  local free_kb
  free_kb=$(df -Pk "$HOME" | awk 'NR==2 {print $4}')
  [ "$free_kb" -gt 102400 ] || warn "Only $((free_kb / 1024)) MB free in your home folder. Old .terraform folders there can be deleted safely."
}

check_aws() {
  ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) \
    || die "AWS credentials don't work here. In CloudShell they come from your console sign-in."
  CALLER_ARN=$(aws sts get-caller-identity --query Arn --output text)
  [ "$ACCOUNT_ID" = "$EXPECTED_ACCOUNT" ] \
    || die "signed in to account $ACCOUNT_ID; the lab lives in $EXPECTED_ACCOUNT"
  info "Signed in as $CALLER_ARN, region $REGION"
}

# The state bucket name: from STATE_BUCKET, the saved settings, a stack's local
# .terraform folder, or by finding the bucket that holds the dns state.
find_state_bucket() {
  local s f b
  if [ -z "${STATE_BUCKET:-}" ]; then
    for s in dns shared compute eks ci; do
      f="$REPO_ROOT/platform/$s/.terraform/terraform.tfstate"
      if [ -f "$f" ]; then
        STATE_BUCKET=$(jq -r '.backend.config.bucket // empty' "$f")
        [ -n "$STATE_BUCKET" ] && break
      fi
    done
  fi
  if [ -z "${STATE_BUCKET:-}" ]; then
    for b in $(aws s3api list-buckets --query 'Buckets[].Name' --output text); do
      if aws s3api head-object --bucket "$b" --key lab01/dns/terraform.tfstate >/dev/null 2>&1; then
        STATE_BUCKET=$b; break
      fi
    done
  fi
  [ -n "${STATE_BUCKET:-}" ] || die "can't find the Terraform state bucket. Run again with STATE_BUCKET=<name> (GitHub: cybserve-lab-platform > Settings > Secrets and variables > Actions > Variables)."
  export STATE_BUCKET TF_VAR_state_bucket=$STATE_BUCKET
  info "Terraform state bucket: $STATE_BUCKET"
}

# ---------------------------------------------------------------- terraform
tf() { local stack=$1; shift; terraform -chdir="$REPO_ROOT/platform/$stack" "$@"; }

# Both stop the script if the state can't be read, rather than reading a failure as
# "empty" and skipping a stack that is still running (and billing).
in_state() {
  local list
  list=$(tf "$1" state list) || die "can't read the $1 state"
  grep -xF "$2" <<<"$list" >/dev/null
}
stack_empty() {
  local list
  list=$(tf "$1" state list) || die "can't read the $1 state"
  [ -z "$list" ]
}

# aws_or_missing NOT_FOUND_ERROR aws-args...: prints the command's output, or "missing"
# when AWS says the thing doesn't exist. Any other error (throttling, expired sign-in)
# stops the script, so a failed lookup is never read as "it's gone". Use it only in a
# plain assignment, x=$(aws_or_missing ...), so the stop reaches the script.
aws_or_missing() {
  local pattern=$1 out err rc=0
  shift
  err=$(mktemp)
  out=$(aws "$@" 2>"$err") || rc=$?
  if [ "$rc" -eq 0 ]; then echo "$out"
  elif grep -q "$pattern" "$err"; then echo missing
  else cat "$err" >&2; rm -f "$err"; die "AWS call failed: aws $1 $2"
  fi
  rm -f "$err"
}

# The database's status, or "gone".
db_status() {
  local s
  s=$(aws_or_missing DBInstanceNotFound rds describe-db-instances --db-instance-identifier "$DB_ID" \
    --query 'DBInstances[0].DBInstanceStatus' --output text)
  [ "$s" = missing ] && s=gone
  echo "$s"
}

# The EKS cluster's status (ACTIVE, CREATING, DELETING...), or "gone".
cluster_status() {
  local s
  s=$(aws_or_missing ResourceNotFoundException eks describe-cluster --name "$CLUSTER" --query cluster.status --output text)
  [ "$s" = missing ] && s=gone
  echo "$s"
}

# A lock is left behind when a run stops part-way, for example when CloudShell times out.
tf_unlock_if_stale() {
  local stack=$1 key="lab01/$1/terraform.tfstate.tflock" tmp id
  aws s3api head-object --bucket "$STATE_BUCKET" --key "$key" >/dev/null 2>&1 || return 0
  tmp=$(mktemp)
  aws s3 cp --quiet "s3://$STATE_BUCKET/$key" "$tmp"
  id=$(jq -r '.ID' "$tmp")
  warn "The $stack state is locked: $(jq -r '"\(.Operation) by \(.Who), since \(.Created)"' "$tmp")"
  info "Remove the lock only if nothing else is running Terraform on $stack: no other"
  info "CloudShell tab, and no GitHub Actions run (Actions tab of cybserve-lab-platform)."
  rm -f "$tmp"
  ask_yes "Remove the stale lock on $stack?" || die "left the lock in place"
  tf "$stack" force-unlock -force "$id"
}

tf_init() {
  local stack=$1
  tf "$stack" init -input=false -reconfigure -lockfile=readonly \
    -backend-config="bucket=$STATE_BUCKET" >/dev/null \
    || die "terraform init failed in platform/$stack (run it by hand to see why)"
  tf_unlock_if_stale "$stack"
}

# ---------------------------------------------------------------- waiting
# wait_for SECONDS "what we wait for" command...: runs the command every 15 s until it
# succeeds or the time runs out.
wait_for() {
  local limit=$1 what=$2 waited=0; shift 2
  until "$@"; do
    [ "$waited" -ge "$limit" ] && return 1
    [ $((waited % 60)) -eq 0 ] && info "waiting for $what ($((waited / 60)) min so far)"
    sleep 15; waited=$((waited + 15))
  done
}

# ---------------------------------------------------------------- what costs money
# Lab resources that cost money. Prints them; prints nothing when all are gone.
# Call it as a plain command (lab_leftovers >file), not inside $(...), so a failed AWS
# call stops the script instead of reading as "nothing left".
lab_leftovers() {
  local v
  v=$(cluster_status); [ "$v" = gone ] || echo "EKS cluster $CLUSTER ($v)"
  v=$(db_status); [ "$v" = gone ] || echo "database $DB_ID ($v)"
  v=$(aws ec2 describe-volumes --filters Name=tag-key,Values=ebs.csi.aws.com/cluster --query 'Volumes[].VolumeId' --output text)
  [ -z "$v" ] || echo "Kubernetes volumes: $v"
  v=$(aws elbv2 describe-load-balancers \
    --query "LoadBalancers[?starts_with(LoadBalancerName,'lab01-') || starts_with(LoadBalancerName,'k8s-')].LoadBalancerName" --output text)
  [ -z "$v" ] || echo "load balancers: $v"
  v=$(aws autoscaling describe-auto-scaling-groups \
    --query "AutoScalingGroups[?starts_with(AutoScalingGroupName,'lab01-') || starts_with(AutoScalingGroupName,'eks-lab02-')].AutoScalingGroupName" --output text)
  [ -z "$v" ] || echo "server groups: $v"
  v=$(aws ec2 describe-nat-gateways --filter Name=state,Values=pending,available "Name=tag:Name,Values=lab01-nat-*" \
    --query 'NatGateways[].NatGatewayId' --output text)
  [ -z "$v" ] || echo "NAT gateways: $v"
  v=$(aws ec2 describe-vpc-endpoints --filters "Name=tag:Name,Values=lab01-vpce-*" Name=vpc-endpoint-type,Values=Interface \
    --query 'VpcEndpoints[].VpcEndpointId' --output text)
  [ -z "$v" ] || echo "interface endpoints: $v"
  return 0
}

# Everything in the region that charges by the hour, lab or not.
whats_running() {
  local out
  say "What is running in $REGION now (anything listed here costs money)"
  show() { if [ -n "$2" ] && [ "$2" != None ]; then printf '    %-26s %s\n' "$1" "$2"; else printf '    %-26s none\n' "$1"; fi; }
  out=$(aws ec2 describe-instances --filters Name=instance-state-name,Values=pending,running,stopping,stopped \
    --query 'Reservations[].Instances[].InstanceId' --output text); show "EC2 instances" "$out"
  out=$(aws ec2 describe-nat-gateways --filter Name=state,Values=pending,available \
    --query 'NatGateways[].NatGatewayId' --output text); show "NAT gateways" "$out"
  out=$(aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName' --output text); show "Load balancers" "$out"
  out=$(aws rds describe-db-instances --query 'DBInstances[].DBInstanceIdentifier' --output text); show "RDS databases" "$out"
  out=$(aws eks list-clusters --query clusters --output text); show "EKS clusters" "$out"
  out=$(aws ec2 describe-volumes --query 'Volumes[].VolumeId' --output text); show "EBS volumes" "$out"
  out=$(aws ec2 describe-addresses --query 'Addresses[].PublicIp' --output text); show "Elastic IPs" "$out"
  # shellcheck disable=SC2016  # backticks are JMESPath literals, not shell
  out=$(aws ec2 describe-vpc-endpoints --filters Name=vpc-endpoint-type,Values=Interface \
    --query 'VpcEndpoints[?State!=`deleted`].VpcEndpointId' --output text); show "Interface endpoints" "$out"
  out=$(aws wafv2 list-web-acls --scope REGIONAL --query 'WebACLs[].Name' --output text); show "WAF web ACLs" "$out"
  say "Kept while paused (small monthly charges)"
  out=$(aws rds describe-db-snapshots --snapshot-type manual \
    --query 'DBSnapshots[].[DBSnapshotIdentifier,AllocatedStorage,Status]' --output text | tr '\t' ' ' | paste -sd ';' -)
  show "Database snapshots" "$out"
  out=$(aws kms describe-key --key-id alias/lab02-cosign --query KeyMetadata.KeyState --output text 2>/dev/null || true)
  show "Image signing key" "$out"
  out=$(aws route53 list-hosted-zones --query "HostedZones[?Name=='$ZONE.'].Id" --output text); show "Route 53 zone" "$out"
}
