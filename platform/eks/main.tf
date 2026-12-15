# Lab 02: an EKS cluster in the Lab 01 VPC, for the Jenkins + Argo CD + Helm delivery path.
# Reads the VPC, subnets and database from the shared stack. Uses the same RDS database.

terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    key          = "lab01/eks/terraform.tfstate"
    region       = "eu-west-2"
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region = var.region
  default_tags { tags = { Project = "cybserve-lab-02", Stack = "eks", ManagedBy = "terraform" } }
}

data "terraform_remote_state" "shared" {
  backend = "s3"
  config  = { bucket = var.state_bucket, key = "lab01/shared/terraform.tfstate", region = var.region }
}

data "terraform_remote_state" "dns" {
  backend = "s3"
  config  = { bucket = var.state_bucket, key = "lab01/dns/terraform.tfstate", region = var.region }
}

data "aws_caller_identity" "me" {}

data "aws_security_group" "db" {
  filter {
    name   = "group-name"
    values = ["lab01-db"]
  }
  vpc_id = local.shared.vpc_id
}

locals {
  name    = "lab02"
  shared  = data.terraform_remote_state.shared.outputs
  dns     = data.terraform_remote_state.dns.outputs
  account = data.aws_caller_identity.me.account_id
}

# ---------------------------------------------------------------- cluster
data "aws_iam_policy_document" "eks_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cluster" {
  name               = "${local.name}-eks-cluster"
  assume_role_policy = data.aws_iam_policy_document.eks_assume.json
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_iam_role_policy" "cluster_encryption" {
  name = "use-secrets-key"
  role = aws_iam_role.cluster.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["kms:Encrypt", "kms:Decrypt", "kms:ListGrants", "kms:DescribeKey"]
      Resource = aws_kms_key.eks_secrets.arn
    }]
  })
}

resource "aws_cloudwatch_log_group" "cluster" {
  name              = "/aws/eks/${local.name}/cluster"
  retention_in_days = 7
}

resource "aws_kms_key" "eks_secrets" {
  description             = "Lab 02 EKS secrets envelope encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 7
}

resource "aws_eks_cluster" "main" {
  name     = local.name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn

  # Access entries (IAM -> Kubernetes RBAC) instead of the old aws-auth ConfigMap.
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false
  }

  vpc_config {
    subnet_ids = local.shared.app_subnet_ids
    # Public endpoint so CloudShell can run kubectl; every call still needs IAM auth.
    # Known limit: a private-only endpoint plus a CloudShell VPC environment is tighter.
    endpoint_public_access  = true
    endpoint_private_access = true
  }

  enabled_cluster_log_types = ["api", "audit", "authenticator"]

  # Kubernetes Secrets are encrypted with a key this account controls and can audit,
  # on top of EKS's default encryption.
  encryption_config {
    resources = ["secrets"]
    provider { key_arn = aws_kms_key.eks_secrets.arn }
  }

  # The role must be able to use the secrets key before EKS will accept encryption_config.
  depends_on = [aws_iam_role_policy_attachment.cluster, aws_iam_role_policy.cluster_encryption, aws_cloudwatch_log_group.cluster]
}

# The person running Terraform (and kubectl from CloudShell) is cluster admin.
resource "aws_eks_access_entry" "admin" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = var.admin_principal_arn
}

resource "aws_eks_access_policy_association" "admin" {
  cluster_name  = aws_eks_cluster.main.name
  principal_arn = var.admin_principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  access_scope { type = "cluster" }
  # Both resources only share the principal ARN, so Terraform can't see the order.
  depends_on = [aws_eks_access_entry.admin]
}

# ---------------------------------------------------------------- nodes
data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "node" {
  name               = "${local.name}-eks-node"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset([
    "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly",
    "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy",
    "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore",
  ])
  role       = aws_iam_role.node.name
  policy_arn = each.value
}

resource "aws_eks_node_group" "main" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "${local.name}-main"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = local.shared.app_subnet_ids
  ami_type        = "AL2023_x86_64_STANDARD"
  instance_types  = [var.node_instance_type]
  capacity_type   = "ON_DEMAND"

  # No cluster autoscaler is installed, so max_size only matters if one is added.
  scaling_config {
    min_size     = 2
    desired_size = 2
    max_size     = 3
  }

  update_config { max_unavailable = 1 }

  # Access changes go in before the node group. On the first build, the node group was
  # created in the same second as an access entry, policy association and pod identity
  # associations, and EKS failed it with ClusterUnreachable ("config update").
  depends_on = [
    aws_iam_role_policy_attachment.node,
    aws_eks_access_policy_association.admin,
    aws_eks_pod_identity_association.app,
    aws_eks_pod_identity_association.ci_builder,
    aws_eks_pod_identity_association.lbc,
    aws_eks_pod_identity_association.external_dns,
  ]

  lifecycle { ignore_changes = [scaling_config[0].desired_size] }
}

# Build pods run on their own node. Rootless BuildKit needs seccomp and AppArmor
# unconfined, so the jenkins namespace can't use a Pod Security level; keeping its pods
# off the nodes that run the app limits what a bad build could reach. The taint keeps
# everything else off this node; the build pod template tolerates it and selects it.
resource "aws_eks_node_group" "builds" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "${local.name}-builds"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = local.shared.app_subnet_ids
  ami_type        = "AL2023_x86_64_STANDARD"
  instance_types  = [var.node_instance_type]
  capacity_type   = "ON_DEMAND"

  scaling_config {
    min_size     = 1
    desired_size = 1
    max_size     = 2
  }

  update_config { max_unavailable = 1 }

  labels = { workload = "builds" }
  taint {
    key    = "workload"
    value  = "builds"
    effect = "NO_SCHEDULE"
  }

  depends_on = [aws_eks_node_group.main]

  lifecycle { ignore_changes = [scaling_config[0].desired_size] }
}

resource "aws_eks_addon" "core" {
  for_each     = toset(["vpc-cni", "kube-proxy", "coredns", "eks-pod-identity-agent"])
  cluster_name = aws_eks_cluster.main.name
  addon_name   = each.key
  # The VPC CNI enforces Kubernetes NetworkPolicy when this is on.
  configuration_values = each.key == "vpc-cni" ? jsonencode({ enableNetworkPolicy = "true" }) : null
  depends_on           = [aws_eks_node_group.main]
}

# EBS CSI driver, so Jenkins can keep its home on an encrypted gp3 volume.
resource "aws_iam_role" "ebs_csi" {
  name               = "${local.name}-ebs-csi"
  assume_role_policy = data.aws_iam_policy_document.pods_assume.json
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "aws-ebs-csi-driver"
  pod_identity_association {
    role_arn        = aws_iam_role.ebs_csi.arn
    service_account = "ebs-csi-controller-sa"
  }
  depends_on = [aws_eks_node_group.main, aws_eks_addon.core]
}

# Pods use the cluster security group (attached to the nodes). Let them reach MySQL.
resource "aws_vpc_security_group_ingress_rule" "db_from_eks" {
  security_group_id            = data.aws_security_group.db.id
  referenced_security_group_id = aws_eks_cluster.main.vpc_config[0].cluster_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 3306
  to_port                      = 3306
  description                  = "MySQL from Lab 02 EKS pods"
}

# ---------------------------------------------------------------- image registry
# ECR stands in for Artifactory here: one repository, immutable tags, scanned on push.
resource "aws_ecr_repository" "app" {
  name                 = "lab02/app"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true
  image_scanning_configuration { scan_on_push = true }
  encryption_configuration { encryption_type = "AES256" }
}

resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name
  # Rule 1 keeps the last 20 images promoted to prod (tagged "prod-<n>" at promotion),
  # so the image prod runs can't expire however many dev builds follow. ECR never lets
  # a lower-priority rule expire an image that a higher one selected. Rule 2 keeps the
  # last 20 builds ("build-<n>-<commit>"); cosign's signature artifacts
  # ("sha256-<digest>.sig") match neither, so they never push an image out.
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Keep the last 20 prod releases"
        selection    = { tagStatus = "tagged", tagPatternList = ["prod-*"], countType = "imageCountMoreThan", countNumber = 20 }
        action       = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep the last 20 builds"
        selection    = { tagStatus = "tagged", tagPatternList = ["build-*"], countType = "imageCountMoreThan", countNumber = 20 }
        action       = { type = "expire" }
      },
      {
        rulePriority = 3
        description  = "Remove untagged images after 7 days"
        selection    = { tagStatus = "untagged", countType = "sinceImagePushed", countUnit = "days", countNumber = 7 }
        action       = { type = "expire" }
      },
    ]
  })
}

# ---------------------------------------------------------------- pod identities
data "aws_iam_policy_document" "pods_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account]
    }
  }
}

# The app: read the RDS-managed database secret, nothing else.
resource "aws_iam_role" "app" {
  name                 = "lab01-k8s-app" # lab01- prefix: carries the lab01 boundary
  assume_role_policy   = data.aws_iam_policy_document.pods_assume.json
  permissions_boundary = "arn:aws:iam::${local.account}:policy/lab01-boundary"
}

resource "aws_iam_role_policy" "app" {
  name = "read-db-secret"
  role = aws_iam_role.app.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = ["secretsmanager:GetSecretValue"], Resource = local.shared.db_secret_arn }]
  })
}

resource "aws_eks_pod_identity_association" "app" {
  for_each        = toset(["lab-dev", "lab-prod"])
  cluster_name    = aws_eks_cluster.main.name
  namespace       = each.key
  service_account = "lab-app"
  role_arn        = aws_iam_role.app.arn
}

# Jenkins build agents: push images to the one ECR repository, nothing else.
resource "aws_iam_role" "ci_builder" {
  name               = "${local.name}-ci-builder"
  assume_role_policy = data.aws_iam_policy_document.pods_assume.json
}

resource "aws_iam_role_policy" "ci_builder" {
  name = "push-app-image"
  role = aws_iam_role.ci_builder.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
      {
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:BatchGetImage",
          "ecr:GetDownloadUrlForLayer", "ecr:DescribeImages", "ecr:DescribeImageScanFindings"
        ]
        Resource = aws_ecr_repository.app.arn
      }
    ]
  })
}

# Image signing key. The private half never leaves KMS; the pipeline signs and verifies
# through the KMS API, and anyone can verify with the public key.
resource "aws_kms_key" "cosign" {
  description              = "Lab 02 image signing (cosign)"
  key_usage                = "SIGN_VERIFY"
  customer_master_key_spec = "ECC_NIST_P256"
  deletion_window_in_days  = 7
  policy                   = data.aws_iam_policy_document.cosign_key.json
}

# Only the build pods' role can sign. Account administrators can manage the key and
# verify with it, but not sign: the account statement leaves out kms:Sign, so no IAM
# policy, not even AdministratorAccess, grants it. An administrator could still rewrite
# this key policy (kms:PutKeyPolicy is part of managing the key); that change is
# recorded in CloudTrail, and the Lab 01 pipeline role is denied every action on Lab 02
# keys (ci stack).
data "aws_iam_policy_document" "cosign_key" {
  statement {
    sid = "AccountManagesAndVerifies"
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.me.account_id}:root"]
    }
    actions = [
      "kms:Create*", "kms:Describe*", "kms:Enable*", "kms:List*", "kms:Put*",
      "kms:Update*", "kms:Revoke*", "kms:Disable*", "kms:Get*", "kms:Delete*",
      "kms:TagResource", "kms:UntagResource", "kms:ScheduleKeyDeletion",
      "kms:CancelKeyDeletion", "kms:Verify",
    ]
    resources = ["*"]
  }
  statement {
    sid = "OnlyBuildPodsSign"
    principals {
      type        = "AWS"
      identifiers = [aws_iam_role.ci_builder.arn]
    }
    actions   = ["kms:Sign", "kms:Verify", "kms:GetPublicKey", "kms:DescribeKey"]
    resources = ["*"]
  }
}

resource "aws_kms_alias" "cosign" {
  name          = "alias/${local.name}-cosign"
  target_key_id = aws_kms_key.cosign.key_id
}

resource "aws_iam_role_policy" "ci_builder_sign" {
  name = "sign-with-cosign-key"
  role = aws_iam_role.ci_builder.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["kms:Sign", "kms:Verify", "kms:GetPublicKey", "kms:DescribeKey"]
      Resource = aws_kms_key.cosign.arn
    }]
  })
}

resource "aws_eks_pod_identity_association" "ci_builder" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "jenkins"
  service_account = "jenkins-agent"
  role_arn        = aws_iam_role.ci_builder.arn
}

# Kyverno checks, when a pod is created in lab-dev or lab-prod, that its image was signed
# by the pipeline's key. To read the signature it needs read-only access to the one ECR
# repository. It never needs the private key: verification uses the public key.
resource "aws_iam_role" "kyverno" {
  name               = "${local.name}-kyverno"
  assume_role_policy = data.aws_iam_policy_document.pods_assume.json
}

resource "aws_iam_role_policy" "kyverno" {
  name = "read-app-image-signatures"
  role = aws_iam_role.kyverno.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
      {
        Effect   = "Allow"
        Action   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:DescribeImages"]
        Resource = aws_ecr_repository.app.arn
      }
    ]
  })
}

resource "aws_eks_pod_identity_association" "kyverno" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kyverno"
  service_account = "kyverno-admission-controller"
  role_arn        = aws_iam_role.kyverno.arn
}

# AWS Load Balancer Controller: turns Ingress objects into ALBs. Policy file is the
# project's own iam_policy.json for v3.8.0.
resource "aws_iam_policy" "lbc" {
  name   = "${local.name}-aws-load-balancer-controller"
  policy = file("${path.module}/lbc-iam-policy.json")
}

resource "aws_iam_role" "lbc" {
  name               = "${local.name}-aws-load-balancer-controller"
  assume_role_policy = data.aws_iam_policy_document.pods_assume.json
}

resource "aws_iam_role_policy_attachment" "lbc" {
  role       = aws_iam_role.lbc.name
  policy_arn = aws_iam_policy.lbc.arn
}

resource "aws_eks_pod_identity_association" "lbc" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.lbc.arn
}

# external-dns: writes the Ingress host names into the lab zone, and only that zone.
resource "aws_iam_role" "external_dns" {
  name               = "${local.name}-external-dns"
  assume_role_policy = data.aws_iam_policy_document.pods_assume.json
}

resource "aws_iam_role_policy" "external_dns" {
  name = "lab-zone-only"
  role = aws_iam_role.external_dns.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["route53:ChangeResourceRecordSets"], Resource = "arn:aws:route53:::hostedzone/${local.dns.zone_id}" },
      { Effect = "Allow", Action = ["route53:ListHostedZones", "route53:ListResourceRecordSets", "route53:ListTagsForResources"], Resource = "*" }
    ]
  })
}

resource "aws_eks_pod_identity_association" "external_dns" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kube-system"
  service_account = "external-dns"
  role_arn        = aws_iam_role.external_dns.arn
}

# ---------------------------------------------------------------- certificate
# One wildcard certificate for the Lab 02 host names (app, dev, Jenkins, Argo CD).
resource "aws_acm_certificate" "wildcard" {
  domain_name       = "*.${local.dns.zone_name}"
  validation_method = "DNS"
  lifecycle { create_before_destroy = true }
}

# ACM gives *.lab.cybserve.co.uk the same validation CNAME as lab.cybserve.co.uk, and
# the dns stack already owns that record. Creating it here as well would let a destroy of
# this stack delete a record the other certificate needs for renewal. So this stack
# only waits for validation against the existing record.
resource "aws_acm_certificate_validation" "wildcard" {
  certificate_arn         = aws_acm_certificate.wildcard.arn
  validation_record_fqdns = [for o in aws_acm_certificate.wildcard.domain_validation_options : trimsuffix(o.resource_record_name, ".")]
}

# ---------------------------------------------------------------- outputs
output "cluster_name" { value = aws_eks_cluster.main.name }
output "ecr_repository_url" { value = aws_ecr_repository.app.repository_url }
output "certificate_arn" { value = aws_acm_certificate_validation.wildcard.certificate_arn }
output "public_subnet_ids" { value = local.shared.public_subnet_ids }
output "db_address" { value = local.shared.db_address }
output "db_name" { value = local.shared.db_name }
output "db_secret_arn" { value = local.shared.db_secret_arn }
output "zone_name" { value = local.dns.zone_name }
output "vpc_id" { value = local.shared.vpc_id }
output "cosign_key" { value = "awskms:///${aws_kms_alias.cosign.name}" }
