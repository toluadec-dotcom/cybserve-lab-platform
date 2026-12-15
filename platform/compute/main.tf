# Compute stack: load balancers, WAF, the two Auto Scaling groups and the DNS alias.
# Safe to destroy and rebuild: the data lives in the shared stack.

terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    key          = "lab01/compute/terraform.tfstate"
    region       = "eu-west-2"
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region = var.region
  default_tags { tags = local.tags }
}

data "terraform_remote_state" "shared" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "lab01/shared/terraform.tfstate"
    region = var.region
  }
}

data "terraform_remote_state" "dns" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "lab01/dns/terraform.tfstate"
    region = var.region
  }
}

# Amazon Linux 2023, read from AWS's public parameter. Note: this moves when AWS
# publishes a new image, which changes the launch template and rolls the servers.
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

locals {
  name   = "lab01"
  shared = data.terraform_remote_state.shared.outputs
  dns    = data.terraform_remote_state.dns.outputs
  tags   = { Project = "cybserve-lab-01", Stack = "compute", ManagedBy = "terraform" }
}

# ---------------------------------------------------------------- external load balancer
resource "aws_s3_bucket" "alb_logs" {
  bucket_prefix = "${local.name}-alb-logs-"
  force_destroy = true
}

resource "aws_s3_bucket_public_access_block" "alb_logs" {
  bucket                  = aws_s3_bucket.alb_logs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "alb_logs" {
  bucket = aws_s3_bucket.alb_logs.id
  rule {
    id     = "expire"
    status = "Enabled"
    filter {}
    expiration { days = 7 }
  }
}

data "aws_caller_identity" "me" {}

resource "aws_s3_bucket_policy" "alb_logs" {
  bucket = aws_s3_bucket.alb_logs.id
  # AWS now recommends the log-delivery service principal in every Region. The path
  # names this account, so no other account's load balancer can write here.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "logdelivery.elasticloadbalancing.amazonaws.com" }
      Action    = "s3:PutObject"
      Resource  = "${aws_s3_bucket.alb_logs.arn}/AWSLogs/${data.aws_caller_identity.me.account_id}/*"
    }]
  })
}

resource "aws_lb" "ext" {
  name                       = "${local.name}-ext"
  load_balancer_type         = "application"
  internal                   = false
  subnets                    = local.shared.public_subnet_ids
  security_groups            = [local.shared.sg_ids.alb_ext]
  drop_invalid_header_fields = true

  access_logs {
    bucket  = aws_s3_bucket.alb_logs.id
    enabled = true
  }

  depends_on = [aws_s3_bucket_policy.alb_logs]
}

resource "aws_lb_target_group" "web" {
  name                 = "${local.name}-web"
  port                 = 80
  protocol             = "HTTP"
  vpc_id               = local.shared.vpc_id
  deregistration_delay = 30

  # Fast failure detection: a dead target stops getting requests within about
  # 10 seconds (2 failed checks x 5 s). Drill 3 measured about 30 s of errors
  # with the earlier 15 s x 3 setting. The load balancer does not retry for us.
  health_check {
    path                = "/health"
    matcher             = "200"
    interval            = 5
    timeout             = 3
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.ext.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"
    redirect {
      port        = "443"
      protocol    = "HTTPS"
      status_code = "HTTP_301"
    }
  }
}

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.ext.arn
  port              = 443
  protocol          = "HTTPS"
  # AWS's recommended policy: TLS 1.3, plus TLS 1.2 with restricted ciphers,
  # and post-quantum hybrid key exchange. The API default (2016-08) has no TLS 1.3.
  ssl_policy      = "ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09"
  certificate_arn = local.dns.certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}

# ---------------------------------------------------------------- WAF
resource "aws_wafv2_web_acl" "ext" {
  name  = "${local.name}-ext"
  scope = "REGIONAL"

  default_action {
    allow {}
  }

  dynamic "rule" {
    for_each = {
      AWSManagedRulesCommonRuleSet          = 10
      AWSManagedRulesKnownBadInputsRuleSet  = 20
      AWSManagedRulesAmazonIpReputationList = 30
    }
    content {
      name     = rule.key
      priority = rule.value
      override_action {
        none {}
      }
      statement {
        managed_rule_group_statement {
          vendor_name = "AWS"
          name        = rule.key
        }
      }
      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = rule.key
        sampled_requests_enabled   = true
      }
    }
  }

  rule {
    name     = "rate-limit-per-ip"
    priority = 40
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit              = 2000
        aggregate_key_type = "IP"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "rate-limit-per-ip"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "${local.name}-ext"
    sampled_requests_enabled   = true
  }
}

resource "aws_wafv2_web_acl_association" "ext" {
  resource_arn = aws_lb.ext.arn
  web_acl_arn  = aws_wafv2_web_acl.ext.arn
}

resource "aws_cloudwatch_log_group" "waf" {
  # WAF requires the name to start with aws-waf-logs-
  name              = "aws-waf-logs-${local.name}"
  retention_in_days = 7
}

resource "aws_wafv2_web_acl_logging_configuration" "ext" {
  resource_arn            = aws_wafv2_web_acl.ext.arn
  log_destination_configs = [aws_cloudwatch_log_group.waf.arn]

  redacted_fields {
    single_header {
      name = "authorization"
    }
  }
  redacted_fields {
    single_header {
      name = "cookie"
    }
  }
}

# ---------------------------------------------------------------- internal load balancer
resource "aws_lb" "int" {
  name               = "${local.name}-int"
  load_balancer_type = "application"
  internal           = true
  subnets            = local.shared.app_subnet_ids
  security_groups    = [local.shared.sg_ids.alb_int]
  # Reject requests with malformed header names (request-smuggling defence).
  drop_invalid_header_fields = true
}

resource "aws_lb_target_group" "app" {
  name                 = "${local.name}-app"
  port                 = 5000
  protocol             = "HTTP"
  vpc_id               = local.shared.vpc_id
  deregistration_delay = 30

  # Liveness, not readiness. On AWS one check does two jobs: it decides routing, and
  # (with ELB health checks on the Auto Scaling group) it decides replacement. A check
  # that includes the database could replace every app server whenever the database is
  # away longer than the Auto Scaling group takes to act (about 1.5 minutes in drill 5);
  # the 8.4 upgrade outage would have done it. /api/live only asks "is gunicorn
  # answering?", so a dead process, or a release where gunicorn won't start, gets
  # replaced, and a database outage doesn't. /api/ready (which does check the database)
  # is used by the pipeline's smoke test.
  health_check {
    path                = "/api/live"
    matcher             = "200"
    interval            = 5
    timeout             = 3
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "int" {
  load_balancer_arn = aws_lb.int.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
}

# ---------------------------------------------------------------- instance roles
data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "tier" {
  for_each           = toset(["web", "app"])
  name               = "${local.name}-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
  # The pipeline may only create roles that carry the lab01 boundary (see ci stack).
  permissions_boundary = var.permissions_boundary_arn == "" ? null : var.permissions_boundary_arn
}

# Session Manager instead of SSH: no key pairs and no port 22 anywhere.
resource "aws_iam_role_policy_attachment" "ssm" {
  for_each   = aws_iam_role.tier
  role       = each.value.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Only the app tier may read the database secret, and only that one secret.
resource "aws_iam_role_policy" "app_secret" {
  name = "read-db-secret"
  role = aws_iam_role.tier["app"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "secretsmanager:GetSecretValue"
      Resource = local.shared.db_secret_arn
    }]
  })
}

resource "aws_iam_instance_profile" "tier" {
  for_each = aws_iam_role.tier
  name     = each.value.name
  role     = each.value.name
}

# ---------------------------------------------------------------- launch templates and ASGs
locals {
  tiers = {
    web = {
      instance_type = var.web_instance_type
      sg            = local.shared.sg_ids.web
      target_group  = aws_lb_target_group.web.arn
      user_data = templatefile("${path.module}/../templates/web_userdata.sh.tftpl", {
        internal_alb = aws_lb.int.dns_name
        index_b64    = filebase64("${path.module}/../app/index.html")
      })
    }
    app = {
      instance_type = var.app_instance_type
      sg            = local.shared.sg_ids.app
      target_group  = aws_lb_target_group.app.arn
      user_data = templatefile("${path.module}/../templates/app_userdata.sh.tftpl", {
        app_b64       = filebase64("${path.module}/../app/app.py")
        region        = var.region
        db_secret_arn = local.shared.db_secret_arn
        db_host       = local.shared.db_address
        db_name       = local.shared.db_name
        app_version   = var.app_version
      })
    }
  }
}

resource "aws_launch_template" "tier" {
  for_each      = local.tiers
  name_prefix   = "${local.name}-${each.key}-"
  image_id      = data.aws_ssm_parameter.al2023.insecure_value
  instance_type = each.value.instance_type
  user_data     = base64encode(each.value.user_data)

  vpc_security_group_ids = [each.value.sg]
  update_default_version = true

  iam_instance_profile {
    name = aws_iam_instance_profile.tier[each.key].name
  }

  # IMDSv2 only, and a hop limit of 1 so nothing in a container could reach it.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = 8
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  tag_specifications {
    resource_type = "instance"
    tags          = merge(local.tags, { Name = "${local.name}-${each.key}", Tier = each.key })
  }
}

resource "aws_autoscaling_group" "tier" {
  for_each            = local.tiers
  name                = "${local.name}-${each.key}"
  min_size            = 2
  max_size            = 4
  vpc_zone_identifier = local.shared.app_subnet_ids
  target_group_arns   = [each.value.target_group]

  # Replaced when the load balancer marks them unhealthy. Both tiers' checks are
  # shallow (nginx answers; gunicorn answers), so a database outage doesn't trigger it.
  health_check_type = "ELB"
  # A new server took 4 min 12 s from launch to healthy in drill 5 (packages install at
  # boot). 600 s keeps the group from killing a server that is still starting.
  health_check_grace_period = 600

  launch_template {
    id      = aws_launch_template.tier[each.key].id
    version = aws_launch_template.tier[each.key].latest_version
  }

  # A new launch template version rolls the servers, keeping at least half in service.
  instance_refresh {
    strategy = "Rolling"
    preferences {
      min_healthy_percentage = 50
    }
  }

  tag {
    key                 = "Name"
    value               = "${local.name}-${each.key}"
    propagate_at_launch = true
  }
}

resource "aws_autoscaling_policy" "cpu" {
  for_each               = aws_autoscaling_group.tier
  name                   = "${each.value.name}-cpu-60"
  autoscaling_group_name = each.value.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }
    target_value = 60
  }
}

# ---------------------------------------------------------------- DNS
resource "aws_route53_record" "site" {
  zone_id = local.dns.zone_id
  name    = local.dns.zone_name
  type    = "A"

  alias {
    name                   = aws_lb.ext.dns_name
    zone_id                = aws_lb.ext.zone_id
    evaluate_target_health = true
  }
}

output "url" {
  value = "https://${local.dns.zone_name}"
}

output "alb_dns_name" {
  value = aws_lb.ext.dns_name
}
