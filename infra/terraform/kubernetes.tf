resource "yandex_iam_service_account" "cluster" {
  name = "${local.name}-cluster"
}
resource "yandex_iam_service_account" "nodes" {
  name = "${local.name}-nodes"
}
resource "yandex_resourcemanager_folder_iam_member" "cluster" {
  for_each  = toset(["k8s.clusters.agent", "vpc.publicAdmin", "load-balancer.admin"])
  folder_id = var.folder_id
  role      = each.value
  member    = "serviceAccount:${yandex_iam_service_account.cluster.id}"
}
resource "yandex_resourcemanager_folder_iam_member" "pull" {
  folder_id = var.folder_id
  role      = "container-registry.images.puller"
  member    = "serviceAccount:${yandex_iam_service_account.nodes.id}"
}

resource "yandex_kubernetes_cluster" "market" {
  depends_on = [
    yandex_resourcemanager_folder_iam_member.cluster,
    yandex_resourcemanager_folder_iam_member.pull
  ]
  name                    = local.name
  network_id              = yandex_vpc_network.market.id
  service_account_id      = yandex_iam_service_account.cluster.id
  node_service_account_id = yandex_iam_service_account.nodes.id
  release_channel         = "REGULAR"
  cluster_ipv4_ranges     = [local.pod_range]
  service_ipv4_range      = local.svc_range
  master {
    version            = var.k8s_version
    public_ip          = false
    security_group_ids = [yandex_vpc_security_group.cluster.id]
    dynamic "master_location" {
      for_each = yandex_vpc_subnet.zone
      content {
        zone      = master_location.key
        subnet_id = master_location.value.id
      }
    }
  }
}

resource "yandex_kubernetes_node_group" "workers" {
  for_each   = yandex_vpc_subnet.zone
  cluster_id = yandex_kubernetes_cluster.market.id
  name       = "${local.name}-workers-${each.key}"
  version    = var.k8s_version
  allocation_policy {
    location { zone = each.key }
  }
  scale_policy {
    fixed_scale { size = var.nodes.per_zone }
  }
  instance_template {
    platform_id = "standard-v3"
    resources {
      cores         = var.nodes.cpu
      core_fraction = 100
      memory        = var.nodes.memory_gib
    }
    boot_disk {
      type = "network-ssd"
      size = var.nodes.disk_gib
    }
    network_interface {
      subnet_ids         = [each.value.id]
      security_group_ids = [yandex_vpc_security_group.cluster.id]
      nat                = false
    }
  }
}
