mock_provider "google" {
  mock_data "google_project" {
    defaults = { number = "123456789" }
  }
  mock_resource "google_service_account" {
    defaults = { email = "orbit-test-nodes@orbit-test-123.iam.gserviceaccount.com" }
  }
}

variables {
  name                       = "orbit-test"
  project_id                 = "orbit-test-123"
  network_id                 = "projects/orbit-test-123/global/networks/orbit-test"
  subnet_id                  = "projects/orbit-test-123/regions/us-central1/subnetworks/orbit-test-nodes"
  pods_range_name            = "pods"
  services_range_name        = "services"
  master_cidr                = "172.16.0.0/28"
  master_authorized_networks = { ci = "203.0.113.0/24" }
  node_pools = {
    general = { machine_type = "e2-standard-4", min_nodes = 1, max_nodes = 3 }
    spot    = { machine_type = "e2-standard-4", min_nodes = 0, max_nodes = 5, spot = true }
  }
}

run "nodes_are_private_and_shielded" {
  command = plan
  assert {
    condition     = google_container_cluster.this.private_cluster_config[0].enable_private_nodes
    error_message = "nodes must not get public ips"
  }
  assert {
    condition     = alltrue([for p in google_container_node_pool.this : p.node_config[0].shielded_instance_config[0].enable_secure_boot])
    error_message = "secure boot on every pool"
  }
}

run "pods_never_see_node_credentials" {
  command = plan
  assert {
    condition     = alltrue([for p in google_container_node_pool.this : p.node_config[0].workload_metadata_config[0].mode == "GKE_METADATA"])
    error_message = "workload identity metadata server on every pool"
  }
  assert {
    condition     = google_container_cluster.this.workload_identity_config[0].workload_pool == "orbit-test-123.svc.id.goog"
    error_message = "workload identity pool"
  }
}

run "secrets_encrypted_and_cluster_protected" {
  command = plan
  assert {
    condition     = google_container_cluster.this.database_encryption[0].state == "ENCRYPTED"
    error_message = "etcd secrets must be encrypted with our key"
  }
  assert {
    condition     = google_container_cluster.this.deletion_protection
    error_message = "a stray destroy shouldn't take the cluster"
  }
}

run "upgrades_surge_and_never_shrink_first" {
  command = plan
  assert {
    condition     = alltrue([for p in google_container_node_pool.this : p.upgrade_settings[0].max_unavailable == 0])
    error_message = "upgrades should add a node before draining one"
  }
  assert {
    condition     = google_container_node_pool.this["spot"].node_config[0].spot && google_container_node_pool.this["spot"].autoscaling[0].location_policy == "ANY"
    error_message = "spot pool should take capacity from whichever zone has it"
  }
}
