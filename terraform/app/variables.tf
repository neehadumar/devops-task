variable "region" {
  description = "AWS region."
  type        = string
  default     = "ap-southeast-1"
}

variable "project" {
  description = "Project name. Must match the global stack - the CI role may only run SSM commands on instances tagged Project=<this>."
  type        = string
  default     = "devops-task"
}

variable "environment" {
  description = "Environment name (staging or production)."
  type        = string

  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "environment must be staging or production."
  }
}

variable "instance_type" {
  description = "EC2 instance type. t3.micro / t4g.micro are Free Tier eligible."
  type        = string
  default     = "t3.micro"
}

variable "architecture" {
  description = "CPU architecture of instance_type: x86_64 (t3) or arm64 (t4g). Picks the matching Amazon Linux 2023 AMI."
  type        = string
  default     = "x86_64"

  validation {
    condition     = contains(["x86_64", "arm64"], var.architecture)
    error_message = "architecture must be x86_64 or arm64."
  }
}

variable "root_volume_size_gb" {
  description = "Root EBS volume size (GiB)."
  type        = number
  default     = 20
}

variable "allowed_ingress_cidrs" {
  description = "CIDRs allowed to reach the app on HTTP/80. Tighten for staging (e.g. office/VPN IPs)."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "subnet_id" {
  description = "Subnet to launch into. Empty = first default subnet of the default VPC."
  type        = string
  default     = ""
}

variable "ecr_repository_name" {
  description = "ECR repository created by the global stack."
  type        = string
  default     = "devops-task"
}

variable "image_tag" {
  description = "Image tag deployed at first boot. Later deploys are done by CI via SSM, so changes to this are ignored after creation. Empty = don't deploy at boot."
  type        = string
  default     = ""
}

variable "log_level" {
  description = "Application log level."
  type        = string
  default     = "info"
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention for container logs."
  type        = number
  default     = 14

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1827, 3653], var.log_retention_days)
    error_message = "log_retention_days must be a value CloudWatch Logs supports (e.g. 7, 14, 30, 90)."
  }
}

variable "container_memory" {
  description = "Memory limit for the app container (Docker --memory)."
  type        = string
  default     = "256m"
}

variable "enable_elastic_ip" {
  description = "Attach an Elastic IP so the URL survives stop/start."
  type        = bool
  default     = true
}

variable "enable_auto_recovery" {
  description = "CloudWatch alarm that auto-recovers the instance on a failed system status check."
  type        = bool
  default     = true
}
