mock_provider "aws" {}

variables {
  zone_id = "Z0000000000000000000"
  domain  = "orbit.example.com"
  hosts = {
    conveyor = "/health"
    ledger   = "/actuator/health/readiness"
  }
  aws = {
    lb_dns_name = "orbit-ingress-0123.elb.us-east-1.amazonaws.com"
    lb_zone_id  = "Z26RNL4JYFTOTI"
  }
  gcp = { ip = "34.120.0.10" }
}

run "one_failover_pair_per_app" {
  command = plan

  assert {
    condition     = length(aws_route53_record.primary) == 2 && length(aws_route53_record.secondary) == 2
    error_message = "every app needs a primary and a secondary record"
  }
  assert {
    condition     = one(aws_route53_record.primary["ledger"].failover_routing_policy).type == "PRIMARY"
    error_message = "aws should be primary"
  }
  assert {
    condition     = one(aws_route53_record.secondary["ledger"].failover_routing_policy).type == "SECONDARY"
    error_message = "gcp should be secondary"
  }
  assert {
    condition     = aws_route53_record.primary["ledger"].name == aws_route53_record.secondary["ledger"].name
    error_message = "both halves of the pair must share the name users resolve"
  }
}

run "checks_hit_one_cloud_each" {
  command = plan

  assert {
    condition     = length(aws_route53_health_check.app) == 4
    error_message = "one check per app per cloud"
  }
  assert {
    condition     = aws_route53_health_check.app["ledger.gcp"].fqdn == "ledger.gcp.orbit.example.com"
    error_message = "the gcp check must target the gcp-only name, not the failover name"
  }
  assert {
    condition     = aws_route53_health_check.app["ledger.aws"].resource_path == "/actuator/health/readiness"
    error_message = "checks should use each app's readiness path"
  }
  assert {
    condition     = aws_route53_health_check.app["conveyor.aws"].failure_threshold == 3
    error_message = "three misses take a cloud out"
  }
}

run "fast_ttl_on_secondary" {
  command = plan

  variables {
    ttl = 15
  }

  assert {
    condition     = aws_route53_record.secondary["conveyor"].ttl == 15
    error_message = "ttl should follow the variable"
  }
}
