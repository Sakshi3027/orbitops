# the platform layer on the two local clusters. same module the cloud
# clusters use, pointed at ./kubeconfig. state stays local: there's nothing
# here worth sharing and nobody else touches these clusters.
#   make up && make platform
terraform {
  required_version = ">= 1.6"
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.33"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.16"
    }
  }
}

variable "kubeconfig" {
  type    = string
  default = "../../../kubeconfig"
}

locals {
  apps = {
    ledger   = { cpu = "2", memory = "4Gi", pods = 20 }
    conveyor = { cpu = "2", memory = "2Gi", pods = 20 }
    raft-kv  = { cpu = "1", memory = "2Gi", pods = 10 }
  }
}

provider "kubernetes" {
  alias          = "aws"
  config_path    = var.kubeconfig
  config_context = "orbit-aws"
}

provider "helm" {
  alias = "aws"
  kubernetes {
    config_path    = var.kubeconfig
    config_context = "orbit-aws"
  }
}

provider "kubernetes" {
  alias          = "gcp"
  config_path    = var.kubeconfig
  config_context = "orbit-gcp"
}

provider "helm" {
  alias = "gcp"
  kubernetes {
    config_path    = var.kubeconfig
    config_context = "orbit-gcp"
  }
}

module "aws" {
  source            = "../../modules/cluster-baseline"
  cloud             = "aws"
  apps              = local.apps
  ingress_host_port = true
  providers = {
    kubernetes = kubernetes.aws
    helm       = helm.aws
  }
}

module "gcp" {
  source            = "../../modules/cluster-baseline"
  cloud             = "gcp"
  apps              = local.apps
  ingress_host_port = true
  providers = {
    kubernetes = kubernetes.gcp
    helm       = helm.gcp
  }
}

output "namespaces" {
  value = { aws = module.aws.namespaces, gcp = module.gcp.namespaces }
}
