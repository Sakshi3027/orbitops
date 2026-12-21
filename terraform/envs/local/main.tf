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

variable "central_metrics_url" {
  description = "where the gcp cluster remote writes. the aws node's address on the docker network, set by make platform"
  type        = string
  default     = "http://172.17.0.2:30090/api/v1/write"
}

variable "staging" {
  description = "run the staging copies on the gcp cluster. about 1.5 GB more: fine on a ci runner, too much next to everything else on an 8 GB laptop (TF_VAR_staging=false)"
  type        = bool
  default     = true
}

variable "docker_gateway" {
  description = "the host as seen from inside the cluster nodes"
  type        = string
  default     = "172.17.0.1"
}

variable "gitops_repo" {
  description = "where argo reads gitops/ from. pods here can't reach github, so the default is the git server inside each cluster (scripts/gitops.sh pushes to it)"
  type        = string
  default     = "git://gitserver.argocd.svc.cluster.local/orbitops.git"
}

locals {
  argocd = {
    repo_url   = var.gitops_repo
    root_chart = "../../../gitops/root"
    local      = true
  }
  # pods here reach the internet through a proxy that terminates tls, so
  # kyverno needs its ca to fetch signatures from ghcr and rekor. aws only:
  # with everything else running, one laptop can't hold kyverno twice
  # (it pushed both k3s nodes out of memory). in the cloud every cluster gets it
  image_policy = {
    policies_chart = "../../../policies"
    # only where a tls terminating proxy is in the way (this sandbox);
    # in ci the nodes reach ghcr directly
    extra_ca_file = fileexists(pathexpand("~/.ccr/ca-bundle.crt")) ? pathexpand("~/.ccr/ca-bundle.crt") : null
    # nodes here can't pull, images are preloaded by tag
    pin_digest = false
  }
  # both nodes sit on the docker bridge; each ledgerdb reaches the other's
  # node port there
  ledger_replication = {
    peer_cidrs = ["172.17.0.0/16"]
    peer_ports = [30432, 30433]
  }
  # prod runs on both clouds (they fail over to each other). staging only
  # needs one, and gcp gets it. it's a slim copy: one replica where the app
  # allows it, its own postgres and kafka so test events never reach prod
  # anything onboarded with scripts/new-app.sh, which writes to apps.yaml next
  # to this file. it gets the same quota in staging as in prod
  onboarded = try(yamldecode(file("${path.module}/apps.yaml")).apps, {})
  staging = merge({
    # room for both deployments to surge one pod during a rollout
    ledger   = { cpu = "1", memory = "2560Mi", pods = 6 }
    conveyor = { cpu = "1", memory = "1Gi", pods = 6 }
    raft-kv  = { cpu = "1", memory = "1Gi", pods = 4 }
  }, local.onboarded)
  apps = merge({
    ledger   = { cpu = "2", memory = "4Gi", pods = 20 }
    conveyor = { cpu = "2", memory = "2Gi", pods = 20 }
    raft-kv  = { cpu = "1", memory = "2Gi", pods = 10 }
  }, local.onboarded)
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
  source             = "../../modules/cluster-baseline"
  cloud              = "aws"
  apps               = local.apps
  ingress_host_port  = true
  argocd             = local.argocd
  ledger_replication = local.ledger_replication
  rollouts           = true
  image_policy       = local.image_policy
  # aws holds the central prometheus and grafana; its own prometheus writes
  # to it in cluster
  monitoring = {
    central           = true
    central_node_port = 30090
    remote_write_url  = "http://prometheus-central-server.monitoring.svc/api/v1/write"
    # the global router runs on the host (make router); pods reach the host
    # at the docker bridge gateway
    static_targets = { orbit-router = ["${var.docker_gateway}:9101"] }
  }
  providers = {
    kubernetes = kubernetes.aws
    helm       = helm.aws
  }
}

module "gcp" {
  source             = "../../modules/cluster-baseline"
  cloud              = "gcp"
  apps               = local.apps
  ingress_host_port  = true
  extra_envs         = var.staging ? { staging = local.staging } : {}
  argocd             = merge(local.argocd, { envs = var.staging ? ["prod", "staging"] : ["prod"] })
  monitoring         = { remote_write_url = var.central_metrics_url }
  ledger_replication = local.ledger_replication
  rollouts           = true
  providers = {
    kubernetes = kubernetes.gcp
    helm       = helm.gcp
  }
}

output "namespaces" {
  value = { aws = module.aws.namespaces, gcp = module.gcp.namespaces }
}
