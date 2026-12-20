variable "name" {
  description = "prefix for everything this module creates, e.g. orbit-prod"
  type        = string
}

variable "cidr" {
  description = "vpc range. a /16 leaves room for big private subnets, which eks eats quickly (one ip per pod)"
  type        = string
  default     = "10.20.0.0/16"
}

variable "azs" {
  description = "availability zones to spread across. three is the usual for a cluster that should survive losing one"
  type        = list(string)
}

variable "single_nat_gateway" {
  description = "one nat for the whole vpc instead of one per az. cheaper, but an az outage takes outbound traffic down with it"
  type        = bool
  default     = false
}

variable "cluster_name" {
  description = "eks cluster that will live here, used for the subnet discovery tags the load balancer controller looks for"
  type        = string
}

variable "flow_log_retention_days" {
  type    = number
  default = 30
}

variable "tags" {
  type    = map(string)
  default = {}
}
