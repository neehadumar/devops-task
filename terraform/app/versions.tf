terraform {
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    cloudinit = {
      source  = "hashicorp/cloudinit"
      version = "~> 2.3"
    }
  }

  # Partial configuration - one state file per environment:
  #   terraform init -backend-config=envs/staging.s3.tfbackend
  #   terraform init -reconfigure -backend-config=envs/production.s3.tfbackend
  backend "s3" {
    encrypt      = true
    use_lockfile = true # S3 native state locking (no DynamoDB table needed)
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
      Stack       = "app"
    }
  }
}
