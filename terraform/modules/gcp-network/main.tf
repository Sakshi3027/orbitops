# the gcp side of the network, shaped for a private, vpc native gke cluster:
# one regional subnet with secondary ranges for pods and services, cloud nat
# for outbound (nodes have no public ips), private service access so cloud
# sql gets a private ip in our vpc, and a firewall that starts closed.

locals {
  # each range as [first, last] address as a number, so we can check that
  # nodes, pods, services and the control plane /28 don't overlap. gcp would
  # reject some of these much later in the apply, or worse, accept them
  ranges = {
    for k, cidr in {
      nodes = var.nodes_cidr, pods = var.pods_cidr, services = var.services_cidr, master = var.master_cidr
    } :
    k => [
      for ip in [cidrhost(cidr, 0), cidrhost(cidr, -1)] :
      sum([for i, o in split(".", ip) : tonumber(o) * pow(256, 3 - i)])
    ]
  }
  names = keys(local.ranges)
  overlaps = flatten([
    for i, a in local.names : [
      for b in slice(local.names, i + 1, length(local.names)) : "${a}/${b}"
      if local.ranges[a][0] <= local.ranges[b][1] && local.ranges[b][0] <= local.ranges[a][1]
    ]
  ])
}

resource "google_compute_network" "this" {
  project                 = var.project_id
  name                    = var.name
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"
  # the default 0.0.0.0/0 route to the internet gateway stays, nat uses it;
  # nothing gets an external ip so nothing is reachable from outside
}

resource "google_compute_subnetwork" "nodes" {
  project                  = var.project_id
  name                     = "${var.name}-nodes"
  region                   = var.region
  network                  = google_compute_network.this.id
  ip_cidr_range            = var.nodes_cidr
  private_ip_google_access = true # reach google apis (gcr, artifact registry) without nat

  secondary_ip_range {
    range_name    = "pods"
    ip_cidr_range = var.pods_cidr
  }
  secondary_ip_range {
    range_name    = "services"
    ip_cidr_range = var.services_cidr
  }

  lifecycle {
    precondition {
      condition     = length(local.overlaps) == 0
      error_message = "address ranges overlap: ${join(", ", local.overlaps)}"
    }
  }

  log_config {
    aggregation_interval = "INTERVAL_5_SEC"
    flow_sampling        = var.flow_log_sampling
    metadata             = "INCLUDE_ALL_METADATA"
  }
}

resource "google_compute_router" "this" {
  project = var.project_id
  name    = "${var.name}-router"
  region  = var.region
  network = google_compute_network.this.id
}

resource "google_compute_router_nat" "this" {
  project                            = var.project_id
  name                               = "${var.name}-nat"
  router                             = google_compute_router.this.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
  # pods open a lot of outbound connections; the default 64 ports per vm runs out
  min_ports_per_vm                    = 1024
  enable_dynamic_port_allocation      = true
  max_ports_per_vm                    = 8192
  enable_endpoint_independent_mapping = false

  log_config {
    enable = true
    filter = "ERRORS_ONLY"
  }
}

# ---- private service access (cloud sql private ip) ---------------------------

resource "google_compute_global_address" "services" {
  project       = var.project_id
  name          = "${var.name}-private-services"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 20
  network       = google_compute_network.this.id
}

resource "google_service_networking_connection" "services" {
  network                 = google_compute_network.this.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.services.name]
}

# ---- firewall ---------------------------------------------------------------
# gcp allows all egress and denies all ingress by default. we add only what a
# private gke cluster needs.

resource "google_compute_firewall" "internal" {
  project       = var.project_id
  name          = "${var.name}-allow-internal"
  network       = google_compute_network.this.id
  direction     = "INGRESS"
  priority      = 1000
  source_ranges = [var.nodes_cidr, var.pods_cidr, var.services_cidr]
  allow {
    protocol = "tcp"
  }
  allow {
    protocol = "udp"
  }
  allow {
    protocol = "icmp"
  }
}

# the private control plane calls webhooks running on nodes (cert-manager,
# argo, the ingress controller). without this, admission webhooks time out
resource "google_compute_firewall" "master_webhooks" {
  project       = var.project_id
  name          = "${var.name}-allow-master-webhooks"
  network       = google_compute_network.this.id
  direction     = "INGRESS"
  priority      = 1000
  source_ranges = [var.master_cidr]
  allow {
    protocol = "tcp"
    ports    = ["443", "8443", "9443", "10250"]
  }
}

# ssh only through identity aware proxy, never from the internet
resource "google_compute_firewall" "iap_ssh" {
  project       = var.project_id
  name          = "${var.name}-allow-iap-ssh"
  network       = google_compute_network.this.id
  direction     = "INGRESS"
  priority      = 1000
  source_ranges = ["35.235.240.0/20"]
  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# google's load balancer health checkers
resource "google_compute_firewall" "health_checks" {
  project       = var.project_id
  name          = "${var.name}-allow-health-checks"
  network       = google_compute_network.this.id
  direction     = "INGRESS"
  priority      = 1000
  source_ranges = ["35.191.0.0/16", "130.211.0.0/22"]
  allow {
    protocol = "tcp"
  }
}
