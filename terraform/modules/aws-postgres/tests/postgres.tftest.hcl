mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_region" {
    defaults = { name = "us-east-1" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_resource "aws_kms_key" {
    defaults = { arn = "arn:aws:kms:us-east-1:123456789012:key/mock", key_id = "mock" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_resource "aws_db_instance" {
    defaults = {
      resource_id        = "db-ABCDEFGHIJKL"
      master_user_secret = [{ secret_arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!db-mock" }]
    }
  }
}

variables {
  name                       = "orbit-test"
  vpc_id                     = "vpc-123"
  subnet_ids                 = ["subnet-a", "subnet-b"]
  allowed_security_group_ids = ["sg-cluster"]
  databases                  = ["ledger", "conveyor"]
}

run "locked_down_by_default" {
  command = apply
  assert {
    condition     = aws_db_instance.this.storage_encrypted && !aws_db_instance.this.publicly_accessible && aws_db_instance.this.multi_az
    error_message = "encrypted, private and multi az by default"
  }
  assert {
    condition     = aws_db_instance.this.manage_master_user_password && aws_db_instance.this.password == null
    error_message = "the master password belongs in secrets manager, not in terraform state"
  }
  assert {
    condition     = aws_db_instance.this.deletion_protection && !aws_db_instance.this.skip_final_snapshot
    error_message = "a terraform destroy must not quietly delete the database"
  }
}

run "tls_is_forced" {
  command = apply
  assert {
    condition     = anytrue([for p in aws_db_parameter_group.this.parameter : p.name == "rds.force_ssl" && p.value == "1"])
    error_message = "rds.force_ssl must be on"
  }
}

run "only_the_cluster_gets_in" {
  command = apply
  assert {
    condition     = length(aws_vpc_security_group_ingress_rule.from_cluster) == 1 && aws_vpc_security_group_ingress_rule.from_cluster["sg-cluster"].from_port == 5432
    error_message = "one ingress rule, from the cluster's security group, on 5432"
  }
}

run "iam_connect_arns_per_database" {
  command = apply
  assert {
    condition     = output.iam_connect_arns["ledger"] == "arn:aws:rds-db:us-east-1:123456789012:dbuser:db-ABCDEFGHIJKL/ledger"
    error_message = "unexpected connect arn: ${output.iam_connect_arns["ledger"]}"
  }
}
