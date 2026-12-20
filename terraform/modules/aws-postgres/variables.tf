variable "name" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "subnet_ids" {
  description = "private subnets, at least two azs (rds insists)"
  type        = list(string)
}

variable "allowed_security_group_ids" {
  description = "who may connect on 5432. normally just the eks cluster security group"
  type        = list(string)
}

variable "engine_version" {
  type    = string
  default = "16.4"
}

variable "instance_class" {
  type    = string
  default = "db.m6g.large"
}

variable "storage_gb" {
  type    = number
  default = 50
}

variable "max_storage_gb" {
  description = "storage autoscaling ceiling"
  type        = number
  default     = 500
}

variable "multi_az" {
  type    = bool
  default = true
}

variable "backup_retention_days" {
  type    = number
  default = 14
}

variable "deletion_protection" {
  type    = bool
  default = true
}

variable "databases" {
  description = "app databases this instance hosts; just used for outputs and iam connect policies"
  type        = list(string)
  default     = []
}

variable "tags" {
  type    = map(string)
  default = {}
}
