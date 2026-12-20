# production on gcp: network, gke, cloud sql, and the identities the apps run as.
# state lives in gcs (see ../../bootstrap/gcp):
#   terraform init -backend-config=backend.hcl
terraform {
  required_version = ">= 1.6"
  backend "gcs" {}
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.10"
    }
    google-beta = {
      source  = "hashicorp/google-beta"
      version = "~> 6.10"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  default_labels = {
    project     = "orbitops"
    environment = "prod"
    managed_by  = "terraform"
  }
}

provider "google-beta" {
  project = var.project_id
  region  = var.region
}

locals {
  name = "orbit-prod"
  apps = {
    ledger   = "ledger/payments-ledger"
    conveyor = "conveyor/conveyor"
  }
}

resource "google_project_service" "apis" {
  for_each = toset([
    "compute.googleapis.com",
    "container.googleapis.com",
    "sqladmin.googleapis.com",
    "servicenetworking.googleapis.com",
    "cloudkms.googleapis.com",
    "secretmanager.googleapis.com",
  ])
  service            = each.value
  disable_on_destroy = false
}

module "network" {
  source     = "../../modules/gcp-network"
  name       = local.name
  project_id = var.project_id
  region     = var.region
  depends_on = [google_project_service.apis]
}

module "gke" {
  source                     = "../../modules/gcp-gke"
  name                       = local.name
  project_id                 = var.project_id
  region                     = var.region
  network_id                 = module.network.network_id
  subnet_id                  = module.network.subnet_id
  pods_range_name            = module.network.pods_range_name
  services_range_name        = module.network.services_range_name
  master_cidr                = module.network.master_cidr
  master_authorized_networks = var.api_allowed_cidrs
  node_pools = {
    general = { machine_type = "e2-standard-4", min_nodes = 1, max_nodes = 3 }
    stateful = {
      machine_type = "n2-highmem-2"
      min_nodes    = 1
      max_nodes    = 1
      labels       = { workload = "stateful" }
      taints       = [{ key = "workload", value = "stateful", effect = "NO_SCHEDULE" }]
    }
  }
}

module "app_identities" {
  for_each        = local.apps
  source          = "../../modules/gcp-gke/workload-identity"
  project_id      = var.project_id
  name            = "${local.name}-${each.key}"
  service_account = each.value
  roles           = ["roles/cloudsql.client"]
  depends_on      = [module.gke]
}

module "postgres" {
  source                      = "../../modules/gcp-postgres"
  name                        = "${local.name}-pg"
  project_id                  = var.project_id
  region                      = var.region
  network_id                  = module.network.network_id
  private_services_connection = module.network.private_services_connection
  databases                   = keys(local.apps)
  iam_service_accounts        = [for m in module.app_identities : m.email]
}
