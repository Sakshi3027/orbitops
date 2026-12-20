# cloud sql postgres matching the aws side: private ip only, regional ha,
# tls only, our own kms key, pitr, query insights, and the same flags as the
# rds parameter group. apps log in with workload identity and iam tokens, so
# there are no app passwords at all, and nothing secret lands in terraform state.

data "google_project" "this" {
  project_id = var.project_id
}

resource "google_kms_key_ring" "db" {
  project  = var.project_id
  name     = "${var.name}-sql"
  location = var.region
}

resource "google_kms_crypto_key" "db" {
  name            = "postgres"
  key_ring        = google_kms_key_ring.db.id
  rotation_period = "7776000s"
  lifecycle {
    prevent_destroy = true
  }
}

# cloud sql's service agent encrypts with our key
resource "google_project_service_identity" "sql" {
  provider = google-beta
  project  = var.project_id
  service  = "sqladmin.googleapis.com"
}

resource "google_kms_crypto_key_iam_member" "sql" {
  crypto_key_id = google_kms_crypto_key.db.id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  member        = "serviceAccount:${google_project_service_identity.sql.email}"
}

resource "google_sql_database_instance" "this" {
  project             = var.project_id
  name                = var.name
  region              = var.region
  database_version    = var.database_version
  encryption_key_name = google_kms_crypto_key.db.id
  deletion_protection = var.deletion_protection

  settings {
    tier              = var.tier
    edition           = "ENTERPRISE"
    availability_type = var.high_availability ? "REGIONAL" : "ZONAL"
    disk_type         = "PD_SSD"
    disk_size         = var.disk_gb
    disk_autoresize   = true

    deletion_protection_enabled = var.deletion_protection

    ip_configuration {
      ipv4_enabled                                  = false # no public ip
      private_network                               = var.network_id
      ssl_mode                                      = "ENCRYPTED_ONLY"
      enable_private_path_for_google_cloud_services = true
    }

    backup_configuration {
      enabled                        = true
      start_time                     = "06:00"
      point_in_time_recovery_enabled = true
      transaction_log_retention_days = 7
      backup_retention_settings {
        retained_backups = 14
      }
    }

    maintenance_window {
      day          = 7 # sunday
      hour         = 7
      update_track = "stable"
    }

    insights_config {
      query_insights_enabled  = true
      record_application_tags = true
      record_client_address   = false
    }

    # same settings as the rds parameter group, so the apps behave the same on both clouds
    dynamic "database_flags" {
      for_each = {
        "cloudsql.iam_authentication"         = "on"
        "idle_in_transaction_session_timeout" = "60000"
        "log_min_duration_statement"          = "500"
        "log_lock_waits"                      = "on"
        "log_connections"                     = "on"
        "log_disconnections"                  = "on"
      }
      content {
        name  = database_flags.key
        value = database_flags.value
      }
    }
  }

  depends_on = [google_kms_crypto_key_iam_member.sql, terraform_data.wait_for_peering]
}

# the private ip can't be allocated until the peering exists; this carries
# that dependency across the module boundary
resource "terraform_data" "wait_for_peering" {
  input = var.private_services_connection
}

resource "google_sql_database" "this" {
  for_each = toset(var.databases)
  project  = var.project_id
  instance = google_sql_database_instance.this.name
  name     = each.value
}

# postgres users backed by google service accounts. the username is the
# account email without ".gserviceaccount.com", as cloud sql requires
resource "google_sql_user" "iam" {
  for_each = toset(var.iam_service_accounts)
  project  = var.project_id
  instance = google_sql_database_instance.this.name
  name     = trimsuffix(each.value, ".gserviceaccount.com")
  type     = "CLOUD_IAM_SERVICE_ACCOUNT"
}

resource "google_project_iam_member" "iam_login" {
  for_each = toset(var.iam_service_accounts)
  project  = var.project_id
  role     = "roles/cloudsql.instanceUser"
  member   = "serviceAccount:${each.value}"
}
