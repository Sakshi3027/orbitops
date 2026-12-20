variable "name" {
  type = string
}

variable "kubernetes_version" {
  type    = string
  default = "1.31"
}

variable "vpc_id" {
  type = string
}

variable "subnet_ids" {
  description = "private subnets for the control plane enis and the nodes"
  type        = list(string)
}

variable "public_endpoint" {
  description = "expose the api server to the internet at all. ci and laptops need it unless you run a vpn"
  type        = bool
  default     = true
}

variable "public_endpoint_cidrs" {
  description = "who may reach the public endpoint. lock this to office / ci ranges in real life"
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "node_groups" {
  description = "managed node groups, keyed by name"
  type = map(object({
    instance_types = list(string)
    capacity_type  = optional(string, "ON_DEMAND")
    min_size       = number
    max_size       = number
    desired_size   = number
    disk_gb        = optional(number, 50)
    labels         = optional(map(string), {})
    taints = optional(list(object({
      key    = string
      value  = string
      effect = string
    })), [])
  }))
}

variable "admin_role_arns" {
  description = "iam roles that get cluster admin through eks access entries (no aws-auth configmap)"
  type        = list(string)
  default     = []
}

variable "log_retention_days" {
  type    = number
  default = 30
}

variable "tags" {
  type    = map(string)
  default = {}
}
