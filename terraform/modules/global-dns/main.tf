# the cloud version of router/: route53 health checks every app in both
# clouds and answers dns with aws while aws is healthy, gcp when it isn't.
# each app also gets a per cloud name (ledger.aws.<domain>) that the health
# checks hit, so the check tests that one cloud and not whatever the
# failover record points at right now. the ingresses accept both names.
terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.70"
    }
  }
}

variable "zone_id" {
  description = "route53 hosted zone for domain"
  type        = string
}

variable "domain" {
  description = "e.g. orbit.example.com; apps live at <host>.<domain>"
  type        = string
}

variable "hosts" {
  description = "app name => readiness path the health checks request"
  type        = map(string)
}

variable "aws" {
  description = "primary: the eks ingress load balancer (an nlb), as an alias target"
  type = object({
    lb_dns_name = string
    lb_zone_id  = string
  })
}

variable "gcp" {
  description = "secondary: the gke ingress load balancer's static ip"
  type = object({
    ip = string
  })
}

variable "check" {
  description = "how often to check and how many misses take a cloud out"
  type = object({
    interval          = optional(number, 10)
    failure_threshold = optional(number, 3)
    regions           = optional(list(string), ["us-east-1", "us-west-2", "eu-west-1"])
  })
  default = {}
}

variable "ttl" {
  description = "ttl on the gcp records; resolvers holding the old answer is the slow part of a failover"
  type        = number
  default     = 30
}

locals {
  clouds = ["aws", "gcp"]
  checks = { for pair in setproduct(keys(var.hosts), local.clouds) : "${pair[0]}.${pair[1]}" => {
    host  = pair[0]
    cloud = pair[1]
    path  = var.hosts[pair[0]]
  } }
}

# per cloud names first: the health checks need something that always
# points at one cloud
resource "aws_route53_record" "aws" {
  for_each = var.hosts
  zone_id  = var.zone_id
  name     = "${each.key}.aws.${var.domain}"
  type     = "A"
  alias {
    name                   = var.aws.lb_dns_name
    zone_id                = var.aws.lb_zone_id
    evaluate_target_health = true
  }
}

resource "aws_route53_record" "gcp" {
  for_each = var.hosts
  zone_id  = var.zone_id
  name     = "${each.key}.gcp.${var.domain}"
  type     = "A"
  ttl      = var.ttl
  records  = [var.gcp.ip]
}

resource "aws_route53_health_check" "app" {
  for_each          = local.checks
  type              = "HTTPS"
  fqdn              = "${each.value.host}.${each.value.cloud}.${var.domain}"
  port              = 443
  resource_path     = each.value.path
  enable_sni        = true
  request_interval  = var.check.interval
  failure_threshold = var.check.failure_threshold
  regions           = var.check.regions
  measure_latency   = true
  tags = {
    Name  = "${each.value.host}-${each.value.cloud}"
    host  = each.value.host
    cloud = each.value.cloud
  }
}

# the names users hit: one failover pair per app
resource "aws_route53_record" "primary" {
  for_each        = var.hosts
  zone_id         = var.zone_id
  name            = "${each.key}.${var.domain}"
  type            = "A"
  set_identifier  = "aws"
  health_check_id = aws_route53_health_check.app["${each.key}.aws"].id
  failover_routing_policy {
    type = "PRIMARY"
  }
  alias {
    name                   = var.aws.lb_dns_name
    zone_id                = var.aws.lb_zone_id
    evaluate_target_health = true
  }
}

resource "aws_route53_record" "secondary" {
  for_each        = var.hosts
  zone_id         = var.zone_id
  name            = "${each.key}.${var.domain}"
  type            = "A"
  ttl             = var.ttl
  records         = [var.gcp.ip]
  set_identifier  = "gcp"
  health_check_id = aws_route53_health_check.app["${each.key}.gcp"].id
  failover_routing_policy {
    type = "SECONDARY"
  }
}

output "names" {
  description = "app => name users resolve"
  value       = { for h, r in aws_route53_record.primary : h => r.name }
}

output "health_checks" {
  description = "app.cloud => route53 health check id, for alarms"
  value       = { for k, c in aws_route53_health_check.app : k => c.id }
}
