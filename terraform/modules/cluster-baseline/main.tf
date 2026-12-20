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

variable "extra_envs" {
  description = "more environments on this cluster, env => app namespace => quota. each gets <app>-<env> namespaces and its own data-<env>"
  type = map(map(object({
    cpu    = string
    memory = string
    pods   = number
  })))
  default = {}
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

variable "argocd" {
  description = "install argo cd and the root app that pulls everything else from git. null leaves argo out"
  type = object({
    repo_url   = string
    revision   = optional(string, "main")
    root_chart = string
    # which environments argo runs here. names match gitops/values/<app>/<env>.yaml
    envs = optional(list(string), ["prod"])
    # laptop clusters: in-cluster postgres and kafka, smaller cpu requests
    local = optional(bool, false)
    chart = optional(string, "https://argoproj.github.io/argo-helm")
  })
  default = null
}

locals {
  labels = {
    "app.kubernetes.io/managed-by" = "terraform"
    "orbitops/cloud"               = var.cloud
  }
  # every app namespace on the cluster: prod ones under their own names,
  # other envs suffixed (conveyor-staging)
  app_namespaces = merge(var.apps, merge([
    for env, apps in var.extra_envs : { for app, quota in apps : "${app}-${env}" => quota }
  ]...))
  # platform pieces need more than "restricted" allows (host ports, node metrics)
  platform = merge({
    "ingress-nginx" = "privileged"
    "monitoring"    = "privileged"
    "argocd"        = "baseline"
    # local postgres and kafka; in the cloud this namespace stays empty
    "data" = "baseline"
  }, { for env in keys(var.extra_envs) : "data-${env}" => "baseline" })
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
  for_each = local.app_namespaces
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
  for_each = local.app_namespaces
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
  for_each = local.app_namespaces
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
# gitops. argo itself is the one thing terraform installs by hand; every
# app after it is an argo application read from git
resource "helm_release" "argocd" {
  count      = var.argocd == null ? 0 : 1
  name       = "argocd"
  namespace  = kubernetes_namespace_v1.platform["argocd"].metadata[0].name
  repository = startswith(var.argocd.chart, "http") ? var.argocd.chart : null
  chart      = startswith(var.argocd.chart, "http") ? "argo-cd" : var.argocd.chart
  version    = "7.7.11"
  wait       = true
  timeout    = 600

  values = [yamlencode({
    # sso is out of scope; the admin login is enough for two clusters
    dex            = { enabled = false }
    notifications  = { enabled = false }
    applicationSet = { replicas = 1 }
    configs = {
      params = {
        # tls ends at the ingress
        "server.insecure" = true
        # pick up git changes every minute instead of every three
        "timeout.reconciliation" = "60s"
      }
      cm = {
        # argo stopped checking child application health in 1.8. without it
        # sync waves in the app of apps only order creation, they don't wait
        "resource.customizations.health.argoproj.io_Application" = <<-EOT
          hs = {}
          hs.status = "Progressing"
          hs.message = ""
          if obj.status ~= nil and obj.status.health ~= nil then
            hs.status = obj.status.health.status
            if obj.status.health.message ~= nil then
              hs.message = obj.status.health.message
            end
          end
          return hs
        EOT
        # the hpa owns replicas, so never call that drift
        "resource.customizations.ignoreDifferences.apps_Deployment" = yamlencode({
          jqPathExpressions = [".spec.replicas"]
        })
      }
    }
    global = {
      domain = "argocd.${var.cloud}.orbit.local"
    }
    controller = { resources = { requests = { cpu = "100m", memory = "256Mi" } } }
    repoServer = { resources = { requests = { cpu = "50m", memory = "128Mi" } } }
    server = {
      resources = { requests = { cpu = "50m", memory = "64Mi" } }
      ingress = {
        enabled          = true
        ingressClassName = "nginx"
      }
    }
  })]

  depends_on = [helm_release.ingress]
}

# app of apps: one application that points at gitops/apps for this cloud
resource "helm_release" "argocd_root" {
  count     = var.argocd == null ? 0 : 1
  name      = "argocd-root"
  namespace = kubernetes_namespace_v1.platform["argocd"].metadata[0].name
  chart     = var.argocd.root_chart

  values = [yamlencode({
    cloud    = var.cloud
    envs     = var.argocd.envs
    local    = var.argocd.local
    repoURL  = var.argocd.repo_url
    revision = var.argocd.revision
  })]

  depends_on = [helm_release.argocd]
}

output "namespaces" {
  value = concat(keys(local.platform), keys(local.app_namespaces))
}
