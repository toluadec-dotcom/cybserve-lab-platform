variable "region" {
  type    = string
  default = "eu-west-2"
}

variable "state_bucket" {
  description = "S3 bucket holding the shared and dns state"
  type        = string
}

variable "web_instance_type" {
  type    = string
  default = "t3.micro"
}

variable "app_instance_type" {
  type    = string
  default = "t3.small"
}

variable "app_version" {
  type    = string
  default = "1.0.0"
}

variable "permissions_boundary_arn" {
  description = "ARN of the lab01-boundary policy from the ci stack. Empty until ci is applied."
  type        = string
  default     = ""
}
