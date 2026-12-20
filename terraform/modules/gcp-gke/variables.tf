variable "name" {
  type = string
}

variable "project_id" {
  type = string
}

variable "region" {
  description = "a regional cluster runs the control plane in three zones"
  type        = string
  default     = "us-central1"
}

variable "network_id" {
  type = string
}

variable "subnet_id" {
  type = string
}

variable "pods_range_name" {
  type = string
}

variable "services_range_name" {
  type = string
}

variable "master_cidr" {
  type = string
}

variable "private_endpoint" {
  description = "control plane only reachable from inside the vpc. needs a bastion or vpn for kubectl"
  type        = bool
  default     = false
}

variable "master_authorized_networks" {
  description = "who may reach the control plane at all"
  type        = map(string)
  default     = {}
}

variable "release_channel" {
  type    = string
  default = "REGULAR"
}

variable "node_pools" {
  type = map(object({
    machine_type = string
    min_nodes    = number # per zone
    max_nodes    = number # per zone
    spot         = optional(bool, false)
    disk_gb      = optional(number, 50)
    labels       = optional(map(string), {})
    taints = optional(list(object({
      key    = string
      value  = string
      effect = string
    })), [])
  }))
}

variable "binary_authorization" {
  description = "only run images signed by our ci"
  type        = bool
  default     = false
}
