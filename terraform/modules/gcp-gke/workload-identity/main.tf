# a google service account that exactly one kubernetes service account can
# act as. the gke counterpart of aws-eks/irsa
terraform {
  required_version = ">= 1.6"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.10"
    }
  }
}

variable "project_id" {
  type = string
}

variable "name" {
  description = "google service account id, 6-30 chars"
  type        = string
}

variable "service_account" {
  description = "namespace/name of the kubernetes service account"
  type        = string
  validation {
    condition     = length(split("/", var.service_account)) == 2
    error_message = "use namespace/name"
  }
}

variable "roles" {
  description = "project roles to grant the google service account"
  type        = list(string)
  default     = []
}

resource "google_service_account" "this" {
  project      = var.project_id
  account_id   = var.name
  display_name = "workload identity for ${var.service_account}"
}

resource "google_service_account_iam_member" "bind" {
  service_account_id = google_service_account.this.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[${var.service_account}]"
}

resource "google_project_iam_member" "roles" {
  for_each = toset(var.roles)
  project  = var.project_id
  role     = each.value
  member   = "serviceAccount:${google_service_account.this.email}"
}

output "email" {
  description = "goes on the kubernetes service account as iam.gke.io/gcp-service-account"
  value       = google_service_account.this.email
}
