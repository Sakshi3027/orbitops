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

variable "monitoring" {
  description = <<-EOT
    prometheus on this cluster, labelled with the cloud, shipping everything to
    the central prometheus by remote write. central = true also runs that
    central one here (receiver + cross cloud alerts) and grafana on top of it.
    null leaves monitoring out
  EOT
  type = object({
    remote_write_url = string
    central          = optional(bool, false)
    # expose the central receiver on a node port so other clusters can reach
    # it without a load balancer (local clusters)
    central_node_port = optional(number)
    retention         = optional(string, "2d")
    # things outside the cluster to scrape, job => host:port list (the
    # local global router)
    static_targets = optional(map(list(string)), {})
    storage        = optional(string, "2Gi")
  })
  default = null
}

variable "image_policy" {
  description = <<-EOT
    admission policies for app namespaces through kyverno: images only from
    our registry, and signed by ci. policies_chart is the path to policies/.
    extra_ca_file adds a ca kyverno trusts when it fetches signatures (a
    proxy that terminates tls, locally). null leaves kyverno out
  EOT
  type = object({
    policies_chart = string
    verify         = optional(bool, true)
    pin_digest     = optional(bool, true)
    extra_ca_file  = optional(string)
  })
  default = null
}

variable "rollouts" {
  description = "install argo rollouts, for apps that ship as canaries"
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
  # which environment each namespace belongs to. network policies use it so
  # staging apps can only ever reach staging's data
  ns_env = merge(
    { for app in keys(var.apps) : app => "prod" },
    merge([for env, apps in var.extra_envs : { for app in keys(apps) : "${app}-${env}" => env }]...),
    { data = "prod" },
    { for env in keys(var.extra_envs) : "data-${env}" => env },
  )
  # platform pieces need more than "restricted" allows (host ports, node metrics)
  platform = merge({
    "ingress-nginx" = "privileged"
    "monitoring"    = "privileged"
    "argocd"        = "baseline"
    "argo-rollouts" = "baseline"
    "kyverno"       = "baseline"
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
    }, contains(keys(local.ns_env), each.key) ? { "orbitops/env" = local.ns_env[each.key] } : {})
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
      "orbitops/env"                       = local.ns_env[each.key]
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
      podAnnotations = {
        "prometheus.io/scrape" = "true"
        "prometheus.io/port"   = "10254"
      }
      resources = {
        requests = { cpu = "50m", memory = "90Mi" }
      }
    }
  })]
}
# monitoring. every cluster scrapes itself (pods with prometheus.io
# annotations, nodes, cadvisor) and remote writes everything to one central
# prometheus, so grafana has a single datasource with a cloud label on every
# series. no alertmanager locally: alerts show on the prometheus alerts page
locals {
  mon_dir = "${path.module}/../../../monitoring"
  mon_off = {
    alertmanager             = { enabled = false }
    kube-state-metrics       = { enabled = false }
    prometheus-node-exporter = { enabled = false }
    prometheus-pushgateway   = { enabled = false }
  }
}

resource "helm_release" "prometheus" {
  count      = var.monitoring == null ? 0 : 1
  name       = "prometheus"
  namespace  = kubernetes_namespace_v1.platform["monitoring"].metadata[0].name
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "prometheus"
  version    = "31.3.1"
  wait       = true
  timeout    = 300

  values = [yamlencode(merge(local.mon_off, {
    server = {
      global = {
        scrape_interval     = "30s"
        evaluation_interval = "30s"
        external_labels     = { cloud = var.cloud }
      }
      retention = var.monitoring.retention
      remoteWrite = [{
        url = var.monitoring.remote_write_url
        # the central one only needs what dashboards and alerts use; cadvisor
        # and apiserver series stay local
        write_relabel_configs = [{
          source_labels = ["job"]
          regex         = join("|", concat(["kubernetes-pods", "kubernetes-service-endpoints", "prometheus"], keys(var.monitoring.static_targets)))
          action        = "keep"
        }]
      }]
      persistentVolume = { size = var.monitoring.storage }
      resources = {
        requests = { cpu = "50m", memory = "256Mi" }
        limits   = { memory = "768Mi" }
      }
      ingress = {
        enabled          = true
        ingressClassName = "nginx"
        hosts            = ["prometheus.${var.cloud}.orbit.local"]
      }
    }
    extraScrapeConfigs = length(var.monitoring.static_targets) == 0 ? "" : yamlencode([
      for job, targets in var.monitoring.static_targets : { job_name = job, static_configs = [{ targets = targets }] }
    ])
    serverFiles = {
      "alerting_rules.yml" = yamldecode(file("${local.mon_dir}/alerts.yaml"))
    }
  }))]

  depends_on = [helm_release.ingress, helm_release.prometheus_central]
}

# the one prometheus that sees both clouds. scrapes nothing itself, only
# takes remote writes, and runs the alerts that need both clouds' data
resource "helm_release" "prometheus_central" {
  count      = try(var.monitoring.central, false) ? 1 : 0
  name       = "prometheus-central"
  namespace  = kubernetes_namespace_v1.platform["monitoring"].metadata[0].name
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "prometheus"
  version    = "31.3.1"
  wait       = true
  timeout    = 300

  values = [yamlencode(merge(local.mon_off, {
    server = {
      global           = { evaluation_interval = "30s" }
      extraFlags       = ["web.enable-lifecycle", "web.enable-remote-write-receiver"]
      retention        = var.monitoring.retention
      persistentVolume = { size = var.monitoring.storage }
      resources = {
        requests = { cpu = "50m", memory = "256Mi" }
        limits   = { memory = "768Mi" }
      }
      service = merge(
        { type = var.monitoring.central_node_port == null ? "ClusterIP" : "NodePort" },
        var.monitoring.central_node_port == null ? {} : { nodePort = var.monitoring.central_node_port },
      )
      ingress = {
        enabled          = true
        ingressClassName = "nginx"
        hosts            = ["prometheus.orbit.local"]
      }
    }
    # every built in scrape job off
    scrapeConfigs = { for job in [
      "prometheus", "kubernetes-api-servers", "kubernetes-nodes", "kubernetes-nodes-cadvisor",
      "kubernetes-service-endpoints", "kubernetes-service-endpoints-slow", "prometheus-pushgateway",
      "kubernetes-services", "kubernetes-pods", "kubernetes-pods-slow",
    ] : job => { enabled = false } }
    serverFiles = {
      # the per cluster rules again, now over both clouds, plus the ones
      # only this prometheus can evaluate
      "alerting_rules.yml" = {
        groups = concat(
          yamldecode(file("${local.mon_dir}/alerts.yaml")).groups,
          yamldecode(file("${local.mon_dir}/alerts-central.yaml")).groups,
          yamldecode(file("${local.mon_dir}/slo.yaml")).groups,
        )
      }
    }
  }))]

  depends_on = [helm_release.ingress]
}

resource "kubernetes_config_map_v1" "dashboards" {
  count = try(var.monitoring.central, false) ? 1 : 0
  metadata {
    name      = "grafana-dashboards"
    namespace = kubernetes_namespace_v1.platform["monitoring"].metadata[0].name
  }
  data = { for f in fileset("${local.mon_dir}/dashboards", "*.json") : f => file("${local.mon_dir}/dashboards/${f}") }
}

resource "helm_release" "grafana" {
  count      = try(var.monitoring.central, false) ? 1 : 0
  name       = "grafana"
  namespace  = kubernetes_namespace_v1.platform["monitoring"].metadata[0].name
  repository = "https://grafana-community.github.io/helm-charts"
  chart      = "grafana"
  version    = "15.5.0"
  wait       = true
  timeout    = 300

  values = [yamlencode({
    testFramework = { enabled = false }
    initChownData = { enabled = false }
    resources = {
      requests = { cpu = "25m", memory = "192Mi" }
      limits   = { memory = "512Mi" }
    }
    "grafana.ini" = {
      # anyone on the local network can look, signing in is for editing
      "auth.anonymous" = { enabled = true, org_role = "Viewer" }
      analytics        = { reporting_enabled = false, check_for_updates = false }
    }
    datasources = {
      "datasources.yaml" = {
        apiVersion = 1
        datasources = [{
          name      = "central"
          uid       = "central"
          type      = "prometheus"
          url       = "http://prometheus-central-server.monitoring.svc"
          isDefault = true
        }]
      }
    }
    dashboardProviders = {
      "dashboardproviders.yaml" = {
        apiVersion = 1
        providers = [{
          name    = "orbitops"
          folder  = "orbitops"
          type    = "file"
          options = { path = "/var/lib/grafana/dashboards/orbitops" }
        }]
      }
    }
    # from a configmap terraform writes, so grafana needs no init container
    # to fetch them
    dashboardsConfigMaps = { orbitops = kubernetes_config_map_v1.dashboards[0].metadata[0].name }
    ingress = {
      enabled          = true
      ingressClassName = "nginx"
      hosts            = ["grafana.orbit.local"]
    }
  })]

  depends_on = [helm_release.prometheus_central]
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
        # a volume that binds on first use (local-path, gp3, pd-balanced all do) sits
        # in Pending until a pod mounts it. the backups volume waits for the first
        # nightly run, and argo must not hold the data app on that
        "resource.customizations.health.PersistentVolumeClaim" = <<-EOT
          hs = {}
          if obj.status ~= nil and obj.status.phase == "Lost" then
            hs.status = "Degraded"
            hs.message = "volume lost"
          elseif obj.status ~= nil and obj.status.phase == "Bound" then
            hs.status = "Healthy"
          else
            hs.status = "Healthy"
            hs.message = "waiting for the first pod to use it"
          end
          return hs
        EOT
        # ledger-db.sh scales a database to zero to rebuild it. self heal putting
        # it straight back holds the old volume open and the rebuild hangs
        "resource.customizations.ignoreDifferences.apps_StatefulSet" = yamlencode({
          jqPathExpressions = [".spec.replicas"]
        })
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

# admission: kyverno's admission controller only, no background scans or
# reports. if kyverno is down, pods are still admitted (failure policy
# ignore): a policy engine shouldn't be able to stop a cluster recovering
resource "helm_release" "kyverno" {
  count      = var.image_policy == null ? 0 : 1
  name       = "kyverno"
  namespace  = kubernetes_namespace_v1.platform["kyverno"].metadata[0].name
  repository = "https://kyverno.github.io/kyverno"
  chart      = "kyverno"
  version    = "3.3.4"
  wait       = true
  timeout    = 600

  values = [yamlencode({
    backgroundController = { enabled = false }
    cleanupController    = { enabled = false }
    reportsController    = { enabled = false }
    crds                 = { migration = { enabled = false } }
    webhooksCleanup      = { enabled = false }
    policyReportsCleanup = { enabled = false }
    features = {
      forceFailurePolicyIgnore = { enabled = true }
      admissionReports         = { enabled = false }
    }
    admissionController = merge({
      replicas  = 1
      container = { resources = { requests = { cpu = "50m", memory = "128Mi" }, limits = { memory = "384Mi" } } }
      }, var.image_policy.extra_ca_file == null ? {} : {
      caCertificates = { data = file(var.image_policy.extra_ca_file) }
    })
  })]

  depends_on = [helm_release.ingress]
}

resource "helm_release" "policies" {
  count     = var.image_policy == null ? 0 : 1
  name      = "policies"
  namespace = kubernetes_namespace_v1.platform["kyverno"].metadata[0].name
  chart     = var.image_policy.policies_chart

  values = [yamlencode({
    verify = { enabled = var.image_policy.verify, pinDigest = var.image_policy.pin_digest }
  })]

  depends_on = [helm_release.kyverno]
}

# canaries: the controller moves traffic between stable and canary pods
# through the nginx ingress and rolls back on failed analysis
resource "helm_release" "rollouts" {
  count      = var.rollouts ? 1 : 0
  name       = "argo-rollouts"
  namespace  = kubernetes_namespace_v1.platform["argo-rollouts"].metadata[0].name
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-rollouts"
  version    = "2.39.6"
  wait       = true
  timeout    = 300

  values = [yamlencode({
    dashboard = { enabled = false }
    controller = {
      replicas  = 1
      resources = { requests = { cpu = "25m", memory = "64Mi" }, limits = { memory = "256Mi" } }
      metrics   = { enabled = true }
    }
    podAnnotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/port"   = "8090"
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
