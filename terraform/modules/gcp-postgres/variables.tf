variable "name" {
  type = string
}

variable "project_id" {
  type = string
}

variable "region" {
  type    = string
  default = "us-central1"
}

variable "network_id" {
  type = string
}

variable "private_services_connection" {
  description = "id of the service networking connection from gcp-network; the instance can't get a private ip before it exists"
  type        = string
}

variable "database_version" {
  type    = string
  default = "POSTGRES_16"
}

variable "tier" {
  type    = string
  default = "db-custom-2-7680"
}

variable "disk_gb" {
  type    = number
  default = 50
}

variable "high_availability" {
  type    = bool
  default = true
}

variable "databases" {
  type    = list(string)
  default = []
}

variable "iam_service_accounts" {
  description = "google service accounts (from workload identity) that log in as postgres users with iam tokens"
  type        = list(string)
  default     = []
}

variable "deletion_protection" {
  type    = bool
  default = true
}
