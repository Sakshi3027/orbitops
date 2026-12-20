mock_provider "google" {}

variables {
  name       = "orbit-test"
  project_id = "orbit-test-123"
}

run "vpc_native_ranges_exist" {
  command = plan
  assert {
    condition     = length(google_compute_subnetwork.nodes.secondary_ip_range) == 2
    error_message = "gke needs a pods range and a services range"
  }
  assert {
    condition     = !google_compute_network.this.auto_create_subnetworks
    error_message = "custom mode vpc only, no auto subnets in every region"
  }
  assert {
    condition     = google_compute_subnetwork.nodes.private_ip_google_access
    error_message = "private nodes need private google access"
  }
}

run "nat_has_room_for_busy_pods" {
  command = plan
  assert {
    condition     = google_compute_router_nat.this.min_ports_per_vm >= 1024 && google_compute_router_nat.this.enable_dynamic_port_allocation
    error_message = "default nat port allocation is too small for a node full of pods"
  }
}

run "nothing_opens_ssh_to_the_internet" {
  command = plan
  assert {
    condition = alltrue([
      for fw in [google_compute_firewall.internal, google_compute_firewall.master_webhooks, google_compute_firewall.iap_ssh, google_compute_firewall.health_checks] :
      !contains(fw.source_ranges, "0.0.0.0/0")
    ])
    error_message = "no firewall rule should accept traffic from anywhere"
  }
}

run "ranges_must_not_overlap" {
  command = plan
  variables {
    services_cidr = "10.44.0.0/20"
  }
  expect_failures = [google_compute_subnetwork.nodes]
}
