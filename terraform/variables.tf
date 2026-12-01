variable "aws_region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "eu-west-1"
}

variable "cluster_name" {
  description = "EKS cluster name; also used for karpenter.sh/discovery tags."
  type        = string
  default     = "poc-eks"
}

variable "cluster_version" {
  description = "EKS Kubernetes version."
  type        = string
  default     = "1.37"
}

variable "vpc_cidr" {
  description = "CIDR block for the dedicated VPC."
  type        = string
  default     = "10.0.0.0/16"
}

variable "single_nat_gateway" {
  description = "One shared NAT gateway (cheap, POC) instead of one per AZ (HA)."
  type        = bool
  default     = true
}

variable "karpenter_chart_version" {
  description = "Karpenter Helm chart version."
  type        = string
  default     = "1.15.3"
}

variable "environment" {
  description = "Environment name used in tags."
  type        = string
  default     = "poc"
}
