# runs with `terraform test` against a mocked aws provider: no account, no
# credentials, nothing created. it checks the plan, not the cloud.
mock_provider "aws" {
  mock_data "aws_region" {
    defaults = { name = "us-east-1" }
  }
}

variables {
  name         = "orbit-test"
  cluster_name = "orbit-test"
  azs          = ["us-east-1a", "us-east-1b", "us-east-1c"]
}

run "one_nat_per_az_by_default" {
  command = plan
  assert {
    condition     = length(aws_nat_gateway.this) == 3
    error_message = "expected a nat gateway in every az"
  }
  assert {
    condition     = length(aws_subnet.private) == 3 && length(aws_subnet.public) == 3
    error_message = "expected a public and a private subnet per az"
  }
}

run "single_nat_when_asked" {
  command = plan
  variables {
    single_nat_gateway = true
  }
  assert {
    condition     = length(aws_nat_gateway.this) == 1
    error_message = "single_nat_gateway should create exactly one nat"
  }
}

run "subnets_dont_overlap_and_private_is_bigger" {
  command = plan
  assert {
    condition     = aws_subnet.public[0].cidr_block == "10.20.0.0/20" && aws_subnet.private[0].cidr_block == "10.20.64.0/18"
    error_message = "unexpected subnet layout: ${aws_subnet.public[0].cidr_block}, ${aws_subnet.private[0].cidr_block}"
  }
  assert {
    condition     = length(distinct(concat(aws_subnet.public[*].cidr_block, aws_subnet.private[*].cidr_block))) == 6
    error_message = "subnet ranges repeat"
  }
}

run "subnets_carry_the_eks_discovery_tags" {
  command = plan
  assert {
    condition     = aws_subnet.public[0].tags["kubernetes.io/role/elb"] == "1" && aws_subnet.private[0].tags["kubernetes.io/role/internal-elb"] == "1"
    error_message = "load balancer controller won't find these subnets"
  }
  assert {
    condition     = alltrue([for s in aws_subnet.public : !s.map_public_ip_on_launch])
    error_message = "nothing should get a public ip just by landing in a public subnet"
  }
}
