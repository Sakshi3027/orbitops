output "network_id" {
  value = google_compute_network.this.id
}

output "network_name" {
  value = google_compute_network.this.name
}

output "subnet_id" {
  value = google_compute_subnetwork.nodes.id
}

output "subnet_name" {
  value = google_compute_subnetwork.nodes.name
}

output "pods_range_name" {
  value = "pods"
}

output "services_range_name" {
  value = "services"
}

output "master_cidr" {
  value = var.master_cidr
}

output "private_services_connection" {
  description = "depend on this before creating cloud sql with a private ip"
  value       = google_service_networking_connection.services.id
}
