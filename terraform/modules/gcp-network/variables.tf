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

variable "nodes_cidr" {
  description = "primary range of the subnet, for node ips"
  type        = string
  default     = "10.40.0.0/20"
}

variable "pods_cidr" {
  description = "secondary range gke hands out to pods (vpc native). big, every pod gets a real vpc ip"
  type        = string
  default     = "10.44.0.0/14"
}

variable "services_cidr" {
  description = "secondary range for cluster ip services"
  type        = string
  default     = "10.48.0.0/20"
}

variable "master_cidr" {
  description = "a /28 google peers in for the private control plane. must not overlap anything else"
  type        = string
  default     = "172.16.0.0/28"
}

variable "flow_log_sampling" {
  type    = number
  default = 0.5
}
