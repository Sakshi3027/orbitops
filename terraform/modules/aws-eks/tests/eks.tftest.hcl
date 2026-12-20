mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_resource "aws_eks_cluster" {
    defaults = {
      identity              = [{ oidc = [{ issuer = "https://oidc.eks.us-east-1.amazonaws.com/id/TEST" }] }]
      certificate_authority = [{ data = "bW9jaw==" }]
    }
  }
  # the provider checks arn formats even on mocks, so give the arn-shaped
  # attributes something that looks like one
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_resource "aws_kms_key" {
    defaults = { arn = "arn:aws:kms:us-east-1:123456789012:key/mock" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:mock" }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0123456789abcdef0", latest_version = 1 }
  }
  mock_resource "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-1.amazonaws.com/id/TEST" }
  }
}

mock_provider "tls" {
  mock_data "tls_certificate" {
    defaults = { certificates = [{ sha1_fingerprint = "9e99a48a9960b14926bb7f3b02e22da2b0ab7280" }] }
  }
}

variables {
  name       = "orbit-test"
  vpc_id     = "vpc-123"
  subnet_ids = ["subnet-a", "subnet-b", "subnet-c"]
  node_groups = {
    general = { instance_types = ["m6i.large"], min_size = 2, max_size = 6, desired_size = 3 }
    spot = {
      instance_types = ["m6i.large", "m5.large"]
      capacity_type  = "SPOT"
      min_size       = 0
      max_size       = 10
      desired_size   = 0
      taints         = [{ key = "spot", value = "true", effect = "NO_SCHEDULE" }]
    }
  }
  admin_role_arns = ["arn:aws:iam::123456789012:role/platform-admin"]
}

run "secrets_are_encrypted_with_a_rotating_key" {
  command = apply
  assert {
    condition     = aws_eks_cluster.this.encryption_config[0].resources == toset(["secrets"])
    error_message = "kubernetes secrets must be envelope encrypted"
  }
  assert {
    condition     = aws_kms_key.secrets.enable_key_rotation
    error_message = "kms key rotation should be on"
  }
}

run "nodes_cant_lend_their_role_to_pods" {
  command = apply
  assert {
    condition     = alltrue([for lt in aws_launch_template.node : lt.metadata_options[0].http_tokens == "required" && lt.metadata_options[0].http_put_response_hop_limit == 1])
    error_message = "imdsv2 with hop limit 1 on every node group"
  }
  assert {
    condition     = alltrue([for lt in aws_launch_template.node : lt.block_device_mappings[0].ebs[0].encrypted == "true"])
    error_message = "node disks must be encrypted"
  }
}

run "access_entries_not_aws_auth" {
  command = apply
  assert {
    condition     = aws_eks_cluster.this.access_config[0].authentication_mode == "API"
    error_message = "use eks access entries"
  }
  assert {
    condition     = length(aws_eks_access_policy_association.admins) == 1
    error_message = "each admin role gets the cluster admin policy"
  }
}

run "spot_group_is_tainted_and_api_logs_are_on" {
  command = apply
  assert {
    condition     = aws_eks_node_group.this["spot"].capacity_type == "SPOT" && length(aws_eks_node_group.this["spot"].taint) == 1
    error_message = "spot nodes should only take pods that tolerate them"
  }
  assert {
    condition     = contains(aws_eks_cluster.this.enabled_cluster_log_types, "audit")
    error_message = "audit logs on"
  }
}

run "core_addons_with_their_own_roles" {
  command = apply
  assert {
    condition     = length(aws_eks_addon.this) == 5
    error_message = "expected the five core addons"
  }
  assert {
    condition     = aws_eks_addon.this["vpc-cni"].service_account_role_arn != null && aws_eks_addon.this["coredns"].service_account_role_arn == null
    error_message = "the vpc cni should run on its own irsa role, not the node role"
  }
}
