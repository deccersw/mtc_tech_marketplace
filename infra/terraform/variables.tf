provider "yandex" {
  folder_id = var.folder_id
}

variable "folder_id" {
  type        = string
  description = "Каталог Yandex Cloud окружения. Передаётся через TF_VAR_folder_id."
}

variable "environment" {
  type = string
  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Выберите dev или prod."
  }
}

variable "subnets" {
  type = map(string)
  validation {
    condition = (length(var.subnets) == (var.environment == "prod" ? 3 : 1)
    && alltrue([for cidr in values(var.subnets) : can(cidrnetmask(cidr))]))
    error_message = "Укажите CIDR одной зоны dev или трёх зон prod."
  }
}

variable "k8s_version" { type = string }
variable "nodes" {
  type = object({ per_zone = number, cpu = number, memory_gib = number, disk_gib = number })
}
variable "postgres" {
  type = object({ preset = string, disk_gib = number, backups_days = number, connections = number })
}
variable "cache" {
  type = object({ preset = string, disk_gib = number, shards = number })
}
variable "postgres_password" {
  type      = string
  sensitive = true
  ephemeral = true
}
variable "cache_password" {
  type      = string
  sensitive = true
  ephemeral = true
}
variable "password_version" {
  description = "Увеличить при ротации пары секретов."
  type        = number
  default     = 1
}

locals {
  name      = "market-${var.environment}"
  prod      = var.environment == "prod"
  zones     = sort(keys(var.subnets))
  pod_range = "10.112.0.0/16"
  svc_range = "10.113.0.0/16"
}
