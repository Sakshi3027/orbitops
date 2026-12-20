output "endpoint" {
  value = aws_db_instance.this.address
}

output "port" {
  value = aws_db_instance.this.port
}

output "security_group_id" {
  value = aws_security_group.db.id
}

output "master_secret_arn" {
  description = "secrets manager secret rds keeps the admin password in; external-secrets syncs it into the cluster"
  value       = aws_db_instance.this.master_user_secret[0].secret_arn
}

output "kms_key_arn" {
  value = aws_kms_key.db.arn
}

# what an irsa role needs to log in as a given postgres user with an iam token,
# e.g. iam_connect_arns["ledger"] for the ledger's service account
output "iam_connect_arns" {
  value = {
    for db in var.databases : db => "arn:${data.aws_partition.current.partition}:rds-db:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:dbuser:${aws_db_instance.this.resource_id}/${db}"
  }
}
