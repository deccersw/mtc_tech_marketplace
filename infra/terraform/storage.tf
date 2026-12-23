resource "yandex_mdb_postgresql_cluster" "market" {
  name                = "${local.name}-pg"
  environment         = local.prod ? "PRODUCTION" : "PRESTABLE"
  network_id          = yandex_vpc_network.market.id
  security_group_ids  = [yandex_vpc_security_group.store["postgres"].id]
  deletion_protection = local.prod

  config {
    version                   = "16"
    backup_retain_period_days = var.postgres.backups_days
    backup_window_start {
      hours   = 0
      minutes = 0
    }
    resources {
      resource_preset_id = var.postgres.preset
      disk_type_id       = "network-ssd"
      disk_size          = var.postgres.disk_gib
    }
    postgresql_config = { synchronous_commit = "1" }
    pooler_config { pooling_mode = "TRANSACTION" }
  }
  dynamic "host" {
    for_each = yandex_vpc_subnet.zone
    content {
      zone             = host.key
      subnet_id        = host.value.id
      assign_public_ip = false
    }
  }
}

resource "yandex_mdb_postgresql_user" "market" {
  cluster_id          = yandex_mdb_postgresql_cluster.market.id
  name                = "market"
  password_wo         = var.postgres_password
  password_wo_version = var.password_version
  conn_limit          = var.postgres.connections
}

resource "yandex_mdb_postgresql_database" "market" {
  cluster_id = yandex_mdb_postgresql_cluster.market.id
  name       = "market"
  owner      = yandex_mdb_postgresql_user.market.name
  extension { name = "pg_trgm" }
}

# Один хост на шард в каждой зоне. В dev один нешардированный хост.
resource "yandex_mdb_redis_cluster" "cache" {
  name               = "${local.name}-cache"
  environment        = local.prod ? "PRODUCTION" : "PRESTABLE"
  network_id         = yandex_vpc_network.market.id
  security_group_ids = [yandex_vpc_security_group.store["valkey"].id]
  sharded            = var.cache.shards > 1
  tls_enabled        = true
  announce_hostnames = true
  config {
    version             = "8.0-valkey"
    password_wo         = var.cache_password
    password_wo_version = var.password_version
    maxmemory_policy    = "ALLKEYS_LRU"
    maxmemory_percent   = 70
  }
  resources {
    resource_preset_id = var.cache.preset
    disk_type_id       = "network-ssd"
    disk_size          = var.cache.disk_gib
  }
  dynamic "host" {
    for_each = setproduct(range(var.cache.shards), local.zones)
    content {
      zone             = host.value[1]
      subnet_id        = yandex_vpc_subnet.zone[host.value[1]].id
      shard_name       = var.cache.shards > 1 ? "s${host.value[0] + 1}" : null
      assign_public_ip = false
    }
  }
}
