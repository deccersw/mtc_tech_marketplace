terraform {
  required_version = ">= 1.12.0, < 2.0.0"
  backend "s3" {}
  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "3.1.1"
    }
  }
}
