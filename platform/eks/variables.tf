variable "region" {
  type    = string
  default = "eu-west-2"
}

variable "state_bucket" {
  description = "S3 bucket holding the shared and dns state"
  type        = string
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version. 1.35, 1.36 and 1.37 are in standard support (Dec 2026)."
  type        = string
  default     = "1.36"
}

variable "node_instance_type" {
  type    = string
  default = "t3.large"
}

variable "admin_principal_arn" {
  description = "IAM user or role that gets cluster admin (whoever runs kubectl)"
  type        = string
}
