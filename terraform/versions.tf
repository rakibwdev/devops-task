terraform {
  required_version = ">= 1.10" # needs S3 native state locking (use_lockfile)

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.81"
    }
  }

  # Partial configuration: bucket/region/key are supplied at init time so the same code serves
  # every environment:
  #   terraform init -backend-config=backend.hcl -backend-config="key=staging/terraform.tfstate"
  backend "s3" {}
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project     = var.project
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
