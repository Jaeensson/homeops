terraform {
  required_version = ">= 1.10" # use_lockfile in the S3 backend

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "0.118.0"
    }
    http = {
      source  = "hashicorp/http"
      version = "3.6.3"
    }
    null = {
      source  = "hashicorp/null"
      version = "~> 3.0"
    }
  }

  # Cloudflare R2 (EU jurisdiction). Credentials come from AWS_ACCESS_KEY_ID and
  # AWS_SECRET_ACCESS_KEY, loaded from Infisical by .envrc. The state lives off
  # the cluster on purpose: this configuration creates the cluster's VM.
  backend "s3" {
    bucket                      = "homeops-terraform"
    key                         = "terraform-provision.tfstate"
    region                      = "auto"
    use_lockfile                = true
    skip_requesting_account_id  = true
    skip_credentials_validation = true
    skip_metadata_api_check     = true
    skip_region_validation      = true
    skip_s3_checksum            = true
    use_path_style              = true

    endpoints = {
      s3 = "https://addb64a4629f9314ed07b5fa65f730d7.eu.r2.cloudflarestorage.com"
    }
  }
}

provider "proxmox" {
  endpoint  = var.proxmox_endpoint
  api_token = var.proxmox_token
  insecure  = true

  ssh {
    agent    = true
    username = "root"
  }
}
