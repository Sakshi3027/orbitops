mock_provider "google" {
  mock_resource "google_service_account" {
    defaults = {
      email = "orbit-ledger@orbit-test-123.iam.gserviceaccount.com"
      name  = "projects/orbit-test-123/serviceAccounts/orbit-ledger@orbit-test-123.iam.gserviceaccount.com"
    }
  }
}

variables {
  project_id      = "orbit-test-123"
  name            = "orbit-ledger"
  service_account = "ledger/ledger"
  roles           = ["roles/cloudsql.client"]
}

run "binds_one_kubernetes_service_account" {
  command = apply
  assert {
    condition     = google_service_account_iam_member.bind.member == "serviceAccount:orbit-test-123.svc.id.goog[ledger/ledger]"
    error_message = "unexpected member ${google_service_account_iam_member.bind.member}"
  }
  assert {
    condition     = google_service_account_iam_member.bind.role == "roles/iam.workloadIdentityUser"
    error_message = "wrong role"
  }
}
