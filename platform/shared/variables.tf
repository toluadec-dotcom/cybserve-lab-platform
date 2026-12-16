variable "region" {
  type    = string
  default = "eu-west-2"
}

variable "vpc_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "db_instance_class" {
  type    = string
  default = "db.t3.micro"
}

variable "db_deletion_protection" {
  description = "Set to false only for the final tear-down"
  type        = bool
  default     = true
}

variable "final_snapshot_identifier" {
  description = "Name of the snapshot RDS takes when the database is destroyed. A snapshot with this name must not exist yet."
  type        = string
  default     = "lab01-mysql-final"
}

variable "restore_snapshot_identifier" {
  description = "Create the database from this snapshot. Leave null for a new, empty database. Has no effect once the database exists."
  type        = string
  default     = null
}
