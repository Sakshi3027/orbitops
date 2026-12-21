# network policies for the namespaces this module owns. everything starts
# from deny all, in and out, then opens what the apps actually use:
#
#   app namespaces   in:  ingress-nginx, prometheus
#                    out: dns, and only the data ports the app uses, in its
#                         own env's data namespace (raft-kv gets none)
#   data namespaces  in:  apps of the same env (5432, 9092), prometheus,
#                         each other (kafka talks to itself through its service)
#                    out: dns, each other
#
# what moves inside one app (raft-kv peers) lives in that app's chart, so
# argo owns it. k3s enforces these with its built in kube-router controller.
# platform namespaces (ingress, monitoring, argo) are left open: they talk
# to everything by design.

variable "network_policies" {
  description = "default deny plus the allows above, for app and data namespaces"
  type        = bool
  default     = true
}

variable "data_ports" {
  description = "app => ports it may open to its env's data namespace. apps not listed get none"
  type        = map(list(string))
  default = {
    conveyor = ["5432"]
    ledger   = ["5432", "9092"]
  }
}

locals {
  np_app = var.network_policies ? local.app_namespaces : {}
  # conveyor-staging -> conveyor
  np_base = { for ns in keys(local.np_app) : ns => trimsuffix(ns, local.ns_env[ns] == "prod" ? "" : "-${local.ns_env[ns]}") }
  np_data = var.network_policies ? { for ns, env in local.ns_env : ns => env if startswith(ns, "data") } : {}
  np_all  = merge({ for ns in keys(local.np_app) : ns => "app" }, { for ns in keys(local.np_data) : ns => "data" })
}

resource "kubernetes_network_policy_v1" "default_deny" {
  for_each = local.np_all
  metadata {
    name      = "default-deny"
    namespace = each.key
  }
  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]
  }
  depends_on = [kubernetes_namespace_v1.app, kubernetes_namespace_v1.platform]
}

resource "kubernetes_network_policy_v1" "dns" {
  for_each = local.np_all
  metadata {
    name      = "allow-dns"
    namespace = each.key
  }
  spec {
    pod_selector {}
    policy_types = ["Egress"]
    egress {
      to {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "kube-system" }
        }
        pod_selector {
          match_labels = { "k8s-app" = "kube-dns" }
        }
      }
      ports {
        port     = "53"
        protocol = "UDP"
      }
      ports {
        port     = "53"
        protocol = "TCP"
      }
    }
  }
  depends_on = [kubernetes_namespace_v1.app, kubernetes_namespace_v1.platform]
}

# traffic in from the ingress controller and prometheus. ports are left to
# the services: anything not behind a service port gets no traffic anyway
resource "kubernetes_network_policy_v1" "app_in" {
  for_each = local.np_app
  metadata {
    name      = "allow-ingress-and-metrics"
    namespace = each.key
  }
  spec {
    pod_selector {}
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "ingress-nginx" }
        }
      }
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "monitoring" }
        }
      }
    }
  }
  depends_on = [kubernetes_namespace_v1.app]
}

resource "kubernetes_network_policy_v1" "app_to_data" {
  for_each = { for ns, base in local.np_base : ns => var.data_ports[base] if contains(keys(var.data_ports), base) }
  metadata {
    name      = "allow-own-env-data"
    namespace = each.key
  }
  spec {
    pod_selector {}
    policy_types = ["Egress"]
    egress {
      to {
        namespace_selector {
          match_labels = {
            "orbitops/tier" = "platform"
            "orbitops/env"  = local.ns_env[each.key]
          }
        }
      }
      dynamic "ports" {
        for_each = each.value
        content {
          port     = ports.value
          protocol = "TCP"
        }
      }
    }
  }
  depends_on = [kubernetes_namespace_v1.app]
}

resource "kubernetes_network_policy_v1" "data_in" {
  for_each = local.np_data
  metadata {
    name      = "allow-own-env-apps"
    namespace = each.key
  }
  spec {
    pod_selector {}
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector {
          match_labels = {
            "orbitops/tier" = "app"
            "orbitops/env"  = each.value
          }
        }
      }
      ports {
        port     = "5432"
        protocol = "TCP"
      }
      ports {
        port     = "9092"
        protocol = "TCP"
      }
    }
    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "monitoring" }
        }
      }
    }
    # kafka reaches itself through its own service, and the controller
    # quorum runs on 9093
    ingress {
      from {
        pod_selector {}
      }
    }
  }
  depends_on = [kubernetes_namespace_v1.platform]
}

resource "kubernetes_network_policy_v1" "data_self" {
  for_each = local.np_data
  metadata {
    name      = "allow-within-namespace"
    namespace = each.key
  }
  spec {
    pod_selector {}
    policy_types = ["Egress"]
    egress {
      to {
        pod_selector {}
      }
    }
  }
  depends_on = [kubernetes_namespace_v1.platform]
}

# the ledger's database replicates between clouds. locally the other cloud
# is another node on the docker network, reaching ledgerdb through its node
# port; in the cloud this would be the managed databases' own replication
variable "ledger_replication" {
  description = "cidrs of the other cloud's nodes, and the node ports ledgerdb listens on there"
  type = object({
    peer_cidrs = list(string)
    peer_ports = list(number)
  })
  default = null
}

resource "kubernetes_network_policy_v1" "ledgerdb_peer" {
  count = var.network_policies && var.ledger_replication != null ? 1 : 0
  metadata {
    name      = "allow-ledgerdb-replication"
    namespace = "data"
  }
  spec {
    pod_selector {
      match_labels = { "app.kubernetes.io/name" = "ledgerdb" }
    }
    policy_types = ["Ingress", "Egress"]
    ingress {
      dynamic "from" {
        for_each = var.ledger_replication.peer_cidrs
        content {
          ip_block { cidr = from.value }
        }
      }
      ports {
        port     = "5432"
        protocol = "TCP"
      }
    }
    egress {
      dynamic "to" {
        for_each = var.ledger_replication.peer_cidrs
        content {
          ip_block { cidr = to.value }
        }
      }
      dynamic "ports" {
        for_each = var.ledger_replication.peer_ports
        content {
          port     = tostring(ports.value)
          protocol = "TCP"
        }
      }
    }
  }
  depends_on = [kubernetes_namespace_v1.platform]
}
