# what every cluster gets before any app lands on it, whichever cloud it's
# in: namespaces with pod security levels, quotas and default limits for the
# app namespaces, and an ingress controller. the providers come from the
# caller, so the same module runs against eks, gke or the local clusters.
terraform {
  required_version = ">= 1.6"
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.33"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.16"
    }
  }
}

variable "cloud" {
  description = "aws or gcp, put on every namespace so dashboards and policies can tell clusters apart"
  type        = string
}

variable "apps" {
  description = "app namespace => quota"
  type = map(object({
    cpu    = string
    memory = string
    pods   = number
  }))
}

variable "ingress_chart" {
  description = "path or repo url for the ingress-nginx chart"
  type        = string
  default     = "https://kubernetes.github.io/ingress-nginx"
}

variable "ingress_host_port" {
  description = "bind the controller to the node's port 80/443 (local clusters) instead of a cloud load balancer"
  type        = bool
  default     = false
}

locals {
  labels = {
    "app.kubernetes.io/managed-by" = "terraform"
    "orbitops/cloud"               = var.cloud
  }
  # platform pieces need more than "restricted" allows (host ports, node metrics)
  platform = {
    "ingress-nginx" = "privileged"
    "monitoring"    = "privileged"
    "argocd"        = "baseline"
    # local postgres and kafka; in the cloud this namespace stays empty
    "data" = "baseline"
  }
}

resource "kubernetes_namespace_v1" "platform" {
  for_each = local.platform
  metadata {
    name = each.key
    labels = merge(local.labels, {
      "pod-security.kubernetes.io/enforce" = each.value
      "orbitops/tier"                      = "platform"
    })
  }
}

resource "kubernetes_namespace_v1" "app" {
  for_each = var.apps
  metadata {
    name = each.key
    labels = merge(local.labels, {
      # apps run as non root, no privilege escalation, dropped capabilities
      "pod-security.kubernetes.io/enforce" = "restricted"
      "pod-security.kubernetes.io/warn"    = "restricted"
      "orbitops/tier"                      = "app"
    })
  }
}

resource "kubernetes_resource_quota_v1" "app" {
  for_each = var.apps
  metadata {
    name      = "quota"
    namespace = kubernetes_namespace_v1.app[each.key].metadata[0].name
  }
  spec {
    hard = {
      "requests.cpu"    = each.value.cpu
      "requests.memory" = each.value.memory
      "limits.memory"   = each.value.memory
      "pods"            = each.value.pods
      # loadbalancers cost money; apps go through the ingress
      "services.loadbalancers" = 0
    }
  }
}

# defaults for containers that forget to say what they need, so the quota
# above doesn't reject them outright
resource "kubernetes_limit_range_v1" "app" {
  for_each = var.apps
  metadata {
    name      = "defaults"
    namespace = kubernetes_namespace_v1.app[each.key].metadata[0].name
  }
  spec {
    limit {
      type = "Container"
      default_request = {
        cpu    = "50m"
        memory = "64Mi"
      }
      default = {
        memory = "256Mi"
      }
    }
  }
}

resource "helm_release" "ingress" {
  name       = "ingress-nginx"
  namespace  = kubernetes_namespace_v1.platform["ingress-nginx"].metadata[0].name
  repository = startswith(var.ingress_chart, "http") ? var.ingress_chart : null
  chart      = startswith(var.ingress_chart, "http") ? "ingress-nginx" : var.ingress_chart
  version    = "4.11.3"
  wait       = true
  timeout    = 300

  values = [yamlencode({
    controller = {
      # images are referenced by tag so preloaded copies match
      image = { digest = "" }
      admissionWebhooks = {
        patch = { image = { digest = "" } }
      }
      kind     = var.ingress_host_port ? "DaemonSet" : "Deployment"
      hostPort = { enabled = var.ingress_host_port }
      service  = { type = var.ingress_host_port ? "ClusterIP" : "LoadBalancer" }
      config = {
        # real client ips in logs, and a request id to follow through the apps
        "use-forwarded-headers" = "true"
        "generate-request-id"   = "true"
      }
      metrics = { enabled = true }
      resources = {
        requests = { cpu = "50m", memory = "90Mi" }
      }
    }
  })]
}

output "namespaces" {
  value = concat(keys(local.platform), keys(var.apps))
}
