# Заменить демонстрационные идентификаторы на параметры подготовленных S3 и YDB.
bucket = "marketplace35-state-prod-example"
key    = "market/prod/terraform/terraform.tfstate"
region = "ru-central1"
endpoints = {
  s3       = "https://storage.yandexcloud.net"
  dynamodb = "https://docapi.serverless.yandexcloud.net/ru-central1/example-folder/example-db-prod"
}
dynamodb_table              = "market-prod-locks"
skip_region_validation      = true
skip_credentials_validation = true
skip_requesting_account_id  = true
skip_metadata_api_check     = true
skip_s3_checksum            = true
