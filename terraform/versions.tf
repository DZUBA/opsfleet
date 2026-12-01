terraform {
  required_version = ">= 1.5.7"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.59" # eks module v21 requires >= 6.59
    }
    # helm 3.x: `kubernetes = {}` attribute syntax (not a nested block).
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.1"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.0"
    }
  }

  # Local state: POC only. Use an S3 backend with locking for anything shared.
}
