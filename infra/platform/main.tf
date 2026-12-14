variable "environment" {
  type = string
  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Неизвестное окружение."
  }
}
variable "kubeconfig" { type = string }
variable "context" { type = string }
variable "monitoring_values" {
  type = string
  validation {
    condition     = var.monitoring_values == "monitoring-values-${var.environment}.yaml"
    error_message = "Файл мониторинга должен соответствовать окружению."
  }
}
variable "entrypoint_address" {
  description = "Значение одноимённого output из infra/terraform."
  type        = string
  validation {
    condition     = can(cidrnetmask("${var.entrypoint_address}/32"))
    error_message = "Нужен IPv4 для LoadBalancer."
  }
}
variable "istio_charts_dir" {
  description = "Необязательный путь к manifests/charts из официального дистрибутива указанной версии."
  type        = string
  default     = null
}

provider "helm" {
  kubernetes = {
    config_path    = pathexpand(var.kubeconfig)
    config_context = var.context
  }
}

locals {
  istio_version = "1.29.2"
  istio_repo    = var.istio_charts_dir == null ? "https://istio-release.storage.googleapis.com/charts" : null
  charts        = var.istio_charts_dir
}

resource "helm_release" "base" {
  name             = "istio-base"
  repository       = local.istio_repo
  chart            = local.charts == null ? "base" : "${local.charts}/base"
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
  wait             = true
}

resource "helm_release" "istiod" {
  depends_on       = [helm_release.base]
  name             = "istiod"
  repository       = local.istio_repo
  chart            = local.charts == null ? "istiod" : "${local.charts}/istio-control/istio-discovery"
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
  wait             = true
  values           = [file("${path.module}/istiod-${var.environment}.yaml")]
}

resource "helm_release" "gateway" {
  depends_on       = [helm_release.istiod]
  name             = "istio-ingressgateway"
  repository       = local.istio_repo
  chart            = local.charts == null ? "gateway" : "${local.charts}/gateway"
  version          = local.istio_version
  namespace        = "istio-ingress"
  create_namespace = true
  wait             = true
  timeout          = 900
  values           = [file("${path.module}/gateway-${var.environment}.yaml")]
  set = [{
    name  = "service.loadBalancerIP"
    type  = "string"
    value = var.entrypoint_address
  }]
}

resource "helm_release" "monitoring" {
  name             = "monitoring"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "82.4.0"
  namespace        = "monitoring"
  create_namespace = true
  skip_crds        = false
  wait             = true
  timeout          = 900
  values           = [file("${path.module}/${var.monitoring_values}")]
}
