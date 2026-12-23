environment = "dev"
k8s_version = "1.34"
subnets     = { ru-central1-a = "10.10.0.0/22" }
nodes       = { per_zone = 1, cpu = 4, memory_gib = 8, disk_gib = 64 }
postgres    = { preset = "b2.medium", disk_gib = 10, backups_days = 7, connections = 40 }
cache       = { preset = "hm3-c2-m8", disk_gib = 16, shards = 1 }
