output "kubeconfig_command" {
  value = "gcloud container clusters get-credentials ${module.gke.cluster_name} --region ${var.region} --project ${var.project_id} && kubectl config rename-context gke_${var.project_id}_${var.region}_${module.gke.cluster_name} orbit-gcp"
}

output "cloudsql_connection_name" {
  value = module.postgres.connection_name
}

output "app_service_accounts" {
  description = "goes on each app's service account as iam.gke.io/gcp-service-account"
  value       = { for app, m in module.app_identities : app => m.email }
}
