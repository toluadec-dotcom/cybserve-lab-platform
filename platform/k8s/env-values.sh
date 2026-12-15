#!/usr/bin/env bash
# Prints the first version of envs/<env>/values.yaml for the GitOps repo, built from
# Terraform outputs so no ID is ever copied by hand. After that, people change the file
# by pull request. Run from the root of this repo, after the eks stack is applied:
#   platform/k8s/env-values.sh dev  > ../cybserve-lab-gitops/envs/dev/values.yaml
#   platform/k8s/env-values.sh prod > ../cybserve-lab-gitops/envs/prod/values.yaml
set -euo pipefail
env="${1:?usage: env-values.sh dev|prod}"
out() { terraform -chdir=platform/eks output -raw "$1"; }

db_host=$(out db_address)
db_secret=$(out db_secret_arn)

case "$env" in
  dev)
    cat <<EOF
# Dev. Not on the internet: the pipeline tests it inside the cluster, and people reach
# it with "kubectl -n lab-dev port-forward svc/lab-app 8080:5000".
db:
  host: ${db_host}
  name: lab_dev
  secretArn: ${db_secret}
ingress:
  enabled: false
networkPolicy:
  loadBalancerCidrs: []   # no load balancer in dev: only the pipeline's tests get in
EOF
    ;;
  prod)
    zone=$(out zone_name)
    cert=$(out certificate_arn)
    subnets=$(terraform -chdir=platform/eks output -json public_subnet_ids | jq -r 'join(",")')
    waf=$(aws wafv2 list-web-acls --scope REGIONAL --region eu-west-2 \
      --query "WebACLs[?Name=='lab01-ext'].ARN" --output text)
    [ -n "$waf" ] || { echo "web ACL lab01-ext not found" >&2; exit 1; }
    cat <<EOF
# Prod. Public, behind the Lab 01 web ACL (AWS managed rules and a rate limit).
replicas: 2
db:
  host: ${db_host}
  name: lab_prod
  secretArn: ${db_secret}
ingress:
  enabled: true
  host: k8s.${zone}
  certificateArn: ${cert}
  subnets: "${subnets}"
  wafAclArn: ${waf}
EOF
    ;;
  *) echo "unknown environment: $env" >&2; exit 2 ;;
esac
