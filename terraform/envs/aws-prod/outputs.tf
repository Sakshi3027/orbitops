output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name} --alias orbit-aws"
}

output "postgres_endpoint" {
  value = module.postgres.endpoint
}

output "app_role_arns" {
  description = "goes on each app's service account as eks.amazonaws.com/role-arn"
  value       = { for app, m in module.app_roles : app => m.role_arn }
}

output "nat_ips" {
  value = module.network.nat_public_ips
}
