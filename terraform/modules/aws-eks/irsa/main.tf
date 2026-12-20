# an iam role that exactly one kubernetes service account can assume, through
# the cluster's oidc provider. used here for addons, and by the envs for app
# workloads (the ledger's backup job, external-dns, ...)
terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.70"
    }
  }
}

variable "name" {
  type = string
}

variable "oidc_provider_arn" {
  type = string
}

variable "oidc_issuer" {
  description = "issuer url, with or without https://"
  type        = string
}

variable "service_account" {
  description = "namespace/name of the one service account allowed to assume this role"
  type        = string
  validation {
    condition     = length(split("/", var.service_account)) == 2
    error_message = "use namespace/name"
  }
}

variable "managed_policies" {
  type    = list(string)
  default = []
}

variable "inline_policy" {
  description = "json policy document, if the managed ones don't fit"
  type        = string
  default     = null
}

variable "tags" {
  type    = map(string)
  default = {}
}

locals {
  issuer = replace(var.oidc_issuer, "https://", "")
}

resource "aws_iam_role" "this" {
  name = var.name
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = var.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        # both conditions, or any pod in the cluster could take the role
        StringEquals = {
          "${local.issuer}:sub" = "system:serviceaccount:${replace(var.service_account, "/", ":")}"
          "${local.issuer}:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })
  tags = var.tags
}

resource "aws_iam_role_policy_attachment" "managed" {
  for_each   = toset(var.managed_policies)
  role       = aws_iam_role.this.name
  policy_arn = each.value
}

resource "aws_iam_role_policy" "inline" {
  count  = var.inline_policy == null ? 0 : 1
  name   = "inline"
  role   = aws_iam_role.this.id
  policy = var.inline_policy
}

output "role_arn" {
  value = aws_iam_role.this.arn
}
