# global dns in front of both prod clouds. applied after aws-prod and
# gcp-prod exist, with their ingress load balancer addresses as inputs:
#   terraform init -backend-config=backend.hcl
#   terraform apply -var-file=prod.tfvars
terraform {
  required_version = ">= 1.6"
  backend "s3" {}
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.70"
    }
  }
}

provider "aws" {
  region = "us-east-1"
  default_tags {
    tags = {
      project    = "orbitops"
      managed_by = "terraform"
    }
  }
}

variable "zone_id" {
  type = string
}

variable "domain" {
  type = string
}

variable "aws_lb_dns_name" {
  description = "the eks ingress nlb (kubectl -n ingress-nginx get svc)"
  type        = string
}

variable "aws_lb_zone_id" {
  type = string
}

variable "gcp_ingress_ip" {
  description = "the static ip reserved for the gke ingress"
  type        = string
}

module "dns" {
  source  = "../../modules/global-dns"
  zone_id = var.zone_id
  domain  = var.domain
  hosts = {
    conveyor = "/health"
    ledger   = "/actuator/health/readiness"
    activity = "/actuator/health/readiness"
  }
  aws = { lb_dns_name = var.aws_lb_dns_name, lb_zone_id = var.aws_lb_zone_id }
  gcp = { ip = var.gcp_ingress_ip }
}

output "names" {
  value = module.dns.names
}
