# Long-lived DNS foundation: the delegated zone and the TLS certificate.
# Kept apart from the rest so rebuilding the platform never changes the
# name servers held at the parent zone (GoDaddy), and never re-issues the cert.

terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    key          = "lab01/dns/terraform.tfstate"
    region       = "eu-west-2"
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region = var.region
  default_tags { tags = local.tags }
}

variable "region" {
  type    = string
  default = "eu-west-2"
}

variable "zone_name" {
  type    = string
  default = "lab.cybserve.co.uk"
}

locals {
  tags = { Project = "cybserve-lab-01", Stack = "dns", ManagedBy = "terraform" }
}

resource "aws_route53_zone" "lab" {
  name    = var.zone_name
  comment = "Delegated from cybserve.co.uk (GoDaddy) for the lab platform"

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_acm_certificate" "site" {
  domain_name       = var.zone_name
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "cert_validation" {
  for_each = {
    for o in aws_acm_certificate.site.domain_validation_options : o.domain_name => {
      name   = o.resource_record_name
      type   = o.resource_record_type
      record = o.resource_record_value
    }
  }

  zone_id         = aws_route53_zone.lab.zone_id
  name            = each.value.name
  type            = each.value.type
  records         = [each.value.record]
  ttl             = 300
  allow_overwrite = true
}

# Waits until ACM has issued the certificate, so nothing downstream can use it early.
resource "aws_acm_certificate_validation" "site" {
  certificate_arn         = aws_acm_certificate.site.arn
  validation_record_fqdns = [for r in aws_route53_record.cert_validation : r.fqdn]
}

output "zone_id" {
  value = aws_route53_zone.lab.zone_id
}

output "zone_name" {
  value = aws_route53_zone.lab.name
}

output "name_servers" {
  description = "Add these four as NS records for 'lab' at GoDaddy (cybserve.co.uk)"
  value       = aws_route53_zone.lab.name_servers
}

output "certificate_arn" {
  value = aws_acm_certificate_validation.site.certificate_arn
}
