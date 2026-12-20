mock_provider "google" {
  mock_data "google_project" {
    defaults = { number = "123456789" }
  }
}

mock_provider "google-beta" {
  mock_resource "google_project_service_identity" {
    defaults = { email = "service-123456789@gcp-sa-cloud-sql.iam.gserviceaccount.com" }
  }
}

variables {
  name                        = "orbit-test"
  project_id                  = "orbit-test-123"
  network_id                  = "projects/orbit-test-123/global/networks/orbit-test"
  private_services_connection = "orbit-test:servicenetworking.googleapis.com"
  databases                   = ["ledger", "conveyor"]
  iam_service_accounts        = ["orbit-ledger@orbit-test-123.iam.gserviceaccount.com"]
}

run "private_tls_only_and_highly_available" {
  command = plan
  assert {
    condition     = !google_sql_database_instance.this.settings[0].ip_configuration[0].ipv4_enabled
    error_message = "no public ip"
  }
  assert {
    condition     = google_sql_database_instance.this.settings[0].ip_configuration[0].ssl_mode == "ENCRYPTED_ONLY"
    error_message = "plaintext connections must be refused"
  }
  assert {
    condition     = google_sql_database_instance.this.settings[0].availability_type == "REGIONAL"
    error_message = "regional ha by default"
  }
}

run "point_in_time_recovery_is_on" {
  command = plan
  assert {
    condition     = google_sql_database_instance.this.settings[0].backup_configuration[0].point_in_time_recovery_enabled
    error_message = "pitr must be on"
  }
}

run "apps_use_iam_not_passwords" {
  command = plan
  assert {
    condition     = google_sql_user.iam["orbit-ledger@orbit-test-123.iam.gserviceaccount.com"].name == "orbit-ledger@orbit-test-123.iam"
    error_message = "cloud sql wants the email without .gserviceaccount.com"
  }
  assert {
    condition     = alltrue([for u in google_sql_user.iam : u.type == "CLOUD_IAM_SERVICE_ACCOUNT" && u.password == null])
    error_message = "no password users"
  }
  assert {
    condition     = anytrue([for f in google_sql_database_instance.this.settings[0].database_flags : f.name == "cloudsql.iam_authentication" && f.value == "on"])
    error_message = "iam authentication flag must be on"
  }
}
