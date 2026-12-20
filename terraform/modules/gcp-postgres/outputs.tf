output "connection_name" {
  description = "project:region:instance, what the cloud sql auth proxy connects to"
  value       = google_sql_database_instance.this.connection_name
}

output "private_ip" {
  value = google_sql_database_instance.this.private_ip_address
}

output "iam_users" {
  description = "service account email -> postgres username"
  value       = { for sa, u in google_sql_user.iam : sa => u.name }
}
