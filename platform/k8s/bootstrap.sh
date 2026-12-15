#!/usr/bin/env bash
# Installs the Lab 02 platform services on the EKS cluster, in order, pinned versions.
# Run from CloudShell after `terraform apply` in platform/eks. Safe to run again.
#   ADMIN_CIDR=203.0.113.10/32 GITOPS_DIR=/path/to/cybserve-lab-gitops ./bootstrap.sh
set -euo pipefail
for t in aws terraform kubectl helm envsubst python3; do
  command -v "$t" >/dev/null || { echo "missing tool: $t (envsubst is in the gettext package)"; exit 1; }
done
: "${ADMIN_CIDR:?set ADMIN_CIDR to your public IP /32}"
: "${GITOPS_DIR:?set GITOPS_DIR to a clone of the GitOps repo}"
HERE=$(cd "$(dirname "$0")" && pwd)

LBC_CHART=3.8.0
EXTDNS_CHART=1.24.0
ARGOCD_CHART=10.20.12
JENKINS_CHART=5.15.11
KYVERNO_CHART=3.10.0

cd "$HERE/../eks"
CLUSTER=$(terraform output -raw cluster_name)
# Assign, then export: "export X=$(cmd)" would hide a failed command from set -e.
ZONE=$(terraform output -raw zone_name)
CERT_ARN=$(terraform output -raw certificate_arn)
PUBLIC_SUBNETS=$(terraform output -json public_subnet_ids | python3 -c 'import sys,json;print(",".join(json.load(sys.stdin)))')
VPC_ID=$(terraform output -raw vpc_id)
export ZONE CERT_ARN PUBLIC_SUBNETS ADMIN_CIDR

aws eks update-kubeconfig --name "$CLUSTER" --alias lab02 >/dev/null
kubectl apply -f "$HERE/storageclass-gp3.yaml"
# The gp2 class EKS used to make is not the default; make sure only gp3 is.
kubectl annotate storageclass gp2 storageclass.kubernetes.io/is-default-class- 2>/dev/null || true

helm repo add eks https://aws.github.io/eks-charts >/dev/null
helm repo add external-dns https://kubernetes-sigs.github.io/external-dns/ >/dev/null
helm repo add argo https://argoproj.github.io/argo-helm >/dev/null
helm repo add jenkins https://charts.jenkins.io >/dev/null
helm repo add kyverno https://kyverno.github.io/kyverno/ >/dev/null
helm repo update >/dev/null

helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n kube-system --version "$LBC_CHART" --wait \
  --set clusterName="$CLUSTER" --set region=eu-west-2 --set vpcId="$VPC_ID" \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set keepTLSSecret=true
# keepTLSSecret: without it every upgrade makes a new webhook certificate while the
# running pods still serve the old one, and creating any Service fails until they restart.

helm upgrade --install external-dns external-dns/external-dns \
  -n kube-system --version "$EXTDNS_CHART" --wait \
  --set provider.name=aws --set "domainFilters[0]=$ZONE" --set policy=sync \
  --set txtOwnerId=lab02 --set "sources[0]=ingress" --set serviceAccount.name=external-dns

helm upgrade --install argocd argo/argo-cd -n argocd --create-namespace \
  --version "$ARGOCD_CHART" -f "$HERE/argocd-values.yaml" --wait

kubectl get ns jenkins >/dev/null 2>&1 || kubectl create ns jenkins
kubectl get secret -n jenkins gitops-deploy-key >/dev/null \
  || { echo "create the jenkins/gitops-deploy-key secret first"; exit 1; }
helm upgrade --install jenkins jenkins/jenkins -n jenkins --version "$JENKINS_CHART" \
  -f "$HERE/jenkins-values.yaml" --wait --timeout 15m

# Kyverno admits only signed app images into lab-dev and lab-prod (image-policy.yaml).
# Installed before the apps, so no unsigned pod gets in first. Two replicas: the policy
# fails closed, so one Kyverno pod restarting mustn't block deploys.
helm upgrade --install kyverno kyverno/kyverno -n kyverno --create-namespace \
  --version "$KYVERNO_CHART" --wait --set admissionController.replicas=2
kubectl apply -f "$HERE/image-policy.yaml"
# Every pod Jenkins starts must run on the build nodes, unprivileged (build-pod-policy.yaml).
kubectl apply -f "$HERE/build-pod-policy.yaml"

envsubst < "$HERE/admin-ingress.yaml" | kubectl apply -f -
kubectl apply -f "$GITOPS_DIR/argocd/project.yaml"
kubectl apply -f "$GITOPS_DIR/argocd/lab-dev.yaml" -f "$GITOPS_DIR/argocd/lab-prod.yaml"
echo "Platform services installed."
