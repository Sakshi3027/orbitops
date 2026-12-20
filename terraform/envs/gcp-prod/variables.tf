variable "project_id" {
  type = string
}

variable "region" {
  type    = string
  default = "us-central1"
}

variable "api_allowed_cidrs" {
  description = "name => cidr allowed to reach the gke control plane"
  type        = map(string)
}
