terraform {
  required_version = ">= 1.11" # write-only arguments, S3 state locking
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }

  # Encrypted, versioned, private bucket created by terraform/bootstrap
  backend "s3" {
    bucket       = "ci-artur-sapashev-7260-tfstate"
    key          = "platform/terraform.tfstate"
    region       = "eu-central-1"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { Project = var.resource_prefix }
  }
}
