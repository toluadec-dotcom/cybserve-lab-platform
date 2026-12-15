# CI identity: GitHub Actions gets short-lived AWS credentials through OIDC.
# The pipeline uses no access keys. Pull requests and the plan job can only read and plan;
# applying needs the protected "production" environment, which needs a human approval.
# GitHub repos created after 15 July 2026 use an immutable OIDC subject that includes the
# owner and repo IDs: repo:OWNER@OWNER_ID/REPO@REPO_ID:<context>. Renaming or moving the
# repo doesn't change the IDs, so a look-alike repo can't inherit this trust.
# Trap: an account can hold only one GitHub OIDC provider; if one exists, import it.

terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    key          = "lab01/ci/terraform.tfstate"
    region       = "eu-west-2"
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region = "eu-west-2"
  default_tags { tags = { Project = "cybserve-lab-01", Stack = "ci", ManagedBy = "terraform" } }
}

variable "github_subject" {
  description = "OIDC subject prefix for the platform repo: repo:OWNER@OWNER_ID/REPO@REPO_ID"
  type        = string
  default     = "repo:toluadec-dotcom@232123784/cybserve-lab-platform@1497317354"
}

variable "state_bucket" {
  type = string
}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "trust_plan" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      # Pull requests, and the plan job of the apply workflow on main.
      values = ["${var.github_subject}:pull_request", "${var.github_subject}:ref:refs/heads/main"]
    }
  }
}

data "aws_iam_policy_document" "trust_apply" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    # Only jobs running in the protected environment can take this role.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${var.github_subject}:environment:production"]
    }
  }
}

resource "aws_iam_role" "plan" {
  name                 = "lab01-gha-plan"
  assume_role_policy   = data.aws_iam_policy_document.trust_plan.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy_attachment" "plan_readonly" {
  role       = aws_iam_role.plan.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

# Plan takes the state lock, so it may write and delete lock files, nothing else.
resource "aws_iam_role_policy" "plan_lock" {
  name = "state-lock-only"
  role = aws_iam_role.plan.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["s3:PutObject", "s3:DeleteObject"]
      Resource = "arn:aws:s3:::${var.state_bucket}/lab01/*.tflock"
    }]
  })
}

resource "aws_iam_role" "apply" {
  name                 = "lab01-gha-apply"
  assume_role_policy   = data.aws_iam_policy_document.trust_apply.json
  max_session_duration = 3600
}

# PowerUser covers the platform's services but not IAM.
resource "aws_iam_role_policy_attachment" "apply_poweruser" {
  role       = aws_iam_role.apply.name
  policy_arn = "arn:aws:iam::aws:policy/PowerUserAccess"
}

# IAM only for the platform's own roles and instance profiles (names start lab01-),
# and only if each role carries the boundary below. Without the boundary, a pipeline
# that can create roles can create a lab01- role with AdministratorAccess, pass it
# to an EC2 instance and act as admin through it.
data "aws_caller_identity" "me" {}

locals {
  account = data.aws_caller_identity.me.account_id
  roles   = "arn:aws:iam::${local.account}:role/lab01-*"
}

# The most any lab01- server role can ever do: what Session Manager needs, plus
# reading secrets. The role's own policies still decide what it actually gets.
resource "aws_iam_policy" "boundary" {
  name = "lab01-boundary"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "ssm:DescribeAssociation", "ssm:GetDeployablePatchSnapshotForInstance",
        "ssm:GetDocument", "ssm:DescribeDocument", "ssm:GetManifest",
        "ssm:GetParameter", "ssm:GetParameters", "ssm:ListAssociations",
        "ssm:ListInstanceAssociations", "ssm:PutInventory", "ssm:PutComplianceItems",
        "ssm:PutConfigurePackageResult", "ssm:UpdateAssociationStatus",
        "ssm:UpdateInstanceAssociationStatus", "ssm:UpdateInstanceInformation",
        "ssmmessages:CreateControlChannel", "ssmmessages:CreateDataChannel",
        "ssmmessages:OpenControlChannel", "ssmmessages:OpenDataChannel",
        "ec2messages:AcknowledgeMessage", "ec2messages:DeleteMessage",
        "ec2messages:FailMessage", "ec2messages:GetEndpoint",
        "ec2messages:GetMessages", "ec2messages:SendReply",
      ]
      Resource = "*"
      }, {
      # Only secrets that RDS manages (their names start "rds!").
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = "arn:aws:secretsmanager:*:${local.account}:secret:rds!*"
    }]
  })
}

resource "aws_iam_role_policy" "apply_iam" {
  name = "lab01-iam-only"
  role = aws_iam_role.apply.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ChangeRolePermissionsOnlyWithBoundary"
        Effect   = "Allow"
        Action   = ["iam:CreateRole", "iam:PutRolePermissionsBoundary", "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:PutRolePolicy", "iam:DeleteRolePolicy"]
        Resource = local.roles
        Condition = {
          StringEquals = { "iam:PermissionsBoundary" = aws_iam_policy.boundary.arn }
        }
      },
      {
        Sid    = "ManageLabRolesAndProfiles"
        Effect = "Allow"
        Action = [
          "iam:GetRole", "iam:GetRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies",
          "iam:ListInstanceProfilesForRole", "iam:UpdateRole", "iam:UpdateRoleDescription",
          "iam:DeleteRole", "iam:TagRole", "iam:UntagRole",
          "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile", "iam:GetInstanceProfile",
          "iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile",
          "iam:TagInstanceProfile", "iam:UntagInstanceProfile"
        ]
        Resource = [local.roles, "arn:aws:iam::${local.account}:instance-profile/lab01-*"]
      },
      {
        Sid       = "PassLabRolesToEc2Only"
        Effect    = "Allow"
        Action    = "iam:PassRole"
        Resource  = local.roles
        Condition = { StringEquals = { "iam:PassedToService" = "ec2.amazonaws.com" } }
      },
      {
        # PowerUserAccess allows sts:AssumeRole. The pipeline never needs it, and
        # without this a role it made could be assumed to step around the boundary.
        Sid      = "NeverAssumeOtherRoles"
        Effect   = "Deny"
        Action   = ["sts:AssumeRole", "sts:AssumeRoleWithWebIdentity", "sts:AssumeRoleWithSAML"]
        Resource = "*"
      },
      {
        Sid      = "NeverRemoveTheBoundary"
        Effect   = "Deny"
        Action   = "iam:DeleteRolePermissionsBoundary"
        Resource = "*"
      },
      {
        # The Lab 01 pipeline has no business in Lab 02. PowerUserAccess would otherwise
        # let it give itself cluster admin (eks:CreateAccessEntry, AssociateAccessPolicy)
        # or push images into the Lab 02 repository.
        Sid      = "StayOutOfLab02"
        Effect   = "Deny"
        Action   = ["eks:*"]
        Resource = "*"
      },
      {
        Sid    = "NoWritesToLab02Images"
        Effect = "Deny"
        Action = [
          "ecr:PutImage", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload",
          "ecr:BatchDeleteImage", "ecr:DeleteRepository", "ecr:SetRepositoryPolicy", "ecr:PutLifecyclePolicy"
        ]
        Resource = "arn:aws:ecr:*:${data.aws_caller_identity.me.account_id}:repository/lab02/*"
      },
      {
        # Root on a cluster node would expose the tokens of pods running there. This
        # pipeline never needs to run commands on a server, so every Systems Manager route
        # to one is denied, on any instance: Run Command, Session Manager, State Manager
        # associations and Automation. (A tag condition can't cover these: associations
        # and automations can target instances by tag, so no instance is named.)
        Sid    = "NoRemoteCommands"
        Effect = "Deny"
        Action = [
          "ssm:SendCommand", "ssm:StartSession", "ssm:ResumeSession",
          "ssm:CreateAssociation", "ssm:CreateAssociationBatch", "ssm:UpdateAssociation",
          "ssm:StartAssociationsOnce", "ssm:StartAutomationExecution", "ssm:StartChangeRequestExecution"
        ]
        Resource = "*"
      },
      {
        # Lab 02's keys (image signing, Kubernetes secrets) carry this tag. Denying every
        # KMS action on them also stops the role rewriting a key policy or removing the tag.
        Sid       = "NoUseOfLab02Keys"
        Effect    = "Deny"
        Action    = ["kms:*"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:ResourceTag/Project" = "cybserve-lab-02" } }
      },
      {
        Sid    = "NeverTouchTheCiIdentity"
        Effect = "Deny"
        Action = "iam:*"
        Resource = [
          aws_iam_role.apply.arn, aws_iam_role.plan.arn,
          aws_iam_openid_connect_provider.github.arn, aws_iam_policy.boundary.arn
        ]
      }
    ]
  })
}

output "plan_role_arn" {
  value = aws_iam_role.plan.arn
}

output "apply_role_arn" {
  value = aws_iam_role.apply.arn
}

output "boundary_arn" {
  value = aws_iam_policy.boundary.arn
}
