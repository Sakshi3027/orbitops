variable "region" {
  type    = string
  default = "us-east-1"
}

variable "api_allowed_cidrs" {
  description = "who may reach the eks api: the vpn and the ci runners"
  type        = list(string)
}

variable "admin_role_arns" {
  type = list(string)
}
