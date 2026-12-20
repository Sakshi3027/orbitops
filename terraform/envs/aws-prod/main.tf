# production on aws: network, eks, postgres, and the iam roles the apps run as.
# state lives in s3 with a dynamodb lock (see ../../bootstrap/aws):
#   terraform init -backend-config=backend.hcl
terraform {
  required_version = ">= 1.6"
  backend "s3" {}
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.70"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      project     = "orbitops"
      environment = "prod"
      managed_by  = "terraform"
    }
  }
}

locals {
  name = "orbit-prod"
  apps = {
    # app => kubernetes namespace/service account it runs as
    ledger   = "ledger/payments-ledger"
    conveyor = "conveyor/conveyor"
  }
}

module "network" {
  source       = "../../modules/aws-network"
  name         = local.name
  cluster_name = local.name
  cidr         = "10.20.0.0/16"
  azs          = ["${var.region}a", "${var.region}b", "${var.region}c"]
}

module "eks" {
  source                = "../../modules/aws-eks"
  name                  = local.name
  kubernetes_version    = "1.31"
  vpc_id                = module.network.vpc_id
  subnet_ids            = module.network.private_subnet_ids
  public_endpoint_cidrs = var.api_allowed_cidrs
  admin_role_arns       = var.admin_role_arns
  node_groups = {
    general = {
      instance_types = ["m6i.large"]
      min_size       = 3
      max_size       = 9
      desired_size   = 3
    }
    # raft-kv wants its three replicas on three machines it doesn't share
    # with noisy neighbours
    stateful = {
      instance_types = ["r6i.large"]
      min_size       = 3
      max_size       = 3
      desired_size   = 3
      labels         = { workload = "stateful" }
      taints         = [{ key = "workload", value = "stateful", effect = "NO_SCHEDULE" }]
    }
  }
}

module "postgres" {
  source                     = "../../modules/aws-postgres"
  name                       = "${local.name}-pg"
  vpc_id                     = module.network.vpc_id
  subnet_ids                 = module.network.private_subnet_ids
  allowed_security_group_ids = [module.eks.cluster_security_group_id]
  databases                  = keys(local.apps)
}

# each app can log in to postgres as its own user with an iam token,
# and nothing else
module "app_roles" {
  for_each          = local.apps
  source            = "../../modules/aws-eks/irsa"
  name              = "${local.name}-${each.key}"
  oidc_provider_arn = module.eks.oidc_provider_arn
  oidc_issuer       = module.eks.oidc_issuer
  service_account   = each.value
  inline_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "rds-db:connect"
      Resource = module.postgres.iam_connect_arns[each.key]
    }]
  })
}

# external-secrets reads the rds managed admin secret, for migrations
module "external_secrets_role" {
  source            = "../../modules/aws-eks/irsa"
  name              = "${local.name}-external-secrets"
  oidc_provider_arn = module.eks.oidc_provider_arn
  oidc_issuer       = module.eks.oidc_issuer
  service_account   = "external-secrets/external-secrets"
  inline_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
        Resource = module.postgres.master_secret_arn
      },
      {
        Effect   = "Allow"
        Action   = "kms:Decrypt"
        Resource = module.postgres.kms_key_arn
      }
    ]
  })
}
