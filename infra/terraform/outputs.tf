output "cluster_id" { value = yandex_kubernetes_cluster.market.id }
output "entrypoint_address" { value = yandex_vpc_address.entrypoint.external_ipv4_address[0].address }
output "postgres_master" { value = "c-${yandex_mdb_postgresql_cluster.market.id}.rw.mdb.yandexcloud.net" }
output "cache_seeds" { value = [for h in yandex_mdb_redis_cluster.cache.host : "${h.fqdn}:6380"] }
