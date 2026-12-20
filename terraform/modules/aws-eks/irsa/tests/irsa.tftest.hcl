mock_provider "aws" {}

variables {
  name              = "orbit-test-ledger-backup"
  oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/oidc.eks.us-east-1.amazonaws.com/id/TEST"
  oidc_issuer       = "https://oidc.eks.us-east-1.amazonaws.com/id/TEST"
  service_account   = "ledger/backup"
}

run "trust_is_pinned_to_exactly_one_service_account" {
  command = plan
  assert {
    condition     = jsondecode(aws_iam_role.this.assume_role_policy).Statement[0].Condition.StringEquals["oidc.eks.us-east-1.amazonaws.com/id/TEST:sub"] == "system:serviceaccount:ledger:backup"
    error_message = "the role must only trust ledger/backup"
  }
  assert {
    condition     = jsondecode(aws_iam_role.this.assume_role_policy).Statement[0].Condition.StringEquals["oidc.eks.us-east-1.amazonaws.com/id/TEST:aud"] == "sts.amazonaws.com"
    error_message = "audience must be sts"
  }
}

run "rejects_a_bare_name" {
  command = plan
  variables {
    service_account = "backup"
  }
  expect_failures = [var.service_account]
}
