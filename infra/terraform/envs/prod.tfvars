environment = "prod"
k8s_version = "1.34"
subnets = {
  ru-central1-a = "10.20.0.0/22"
  ru-central1-b = "10.20.4.0/22"
  ru-central1-d = "10.20.8.0/22"
}
nodes    = { per_zone = 4, cpu = 24, memory_gib = 48, disk_gib = 96 }
postgres = { preset = "s3-c96-m576", disk_gib = 6144, backups_days = 30, connections = 900 }
cache    = { preset = "hm3-c2-m8", disk_gib = 16, shards = 6 }
