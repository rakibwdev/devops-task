variable "project" {
  description = "Project name, used as a prefix for resource names."
  type        = string
  default     = "devops-task"
}

variable "environment" {
  description = "Environment name (staging | prod)."
  type        = string

  validation {
    condition     = contains(["staging", "prod"], var.environment)
    error_message = "environment must be staging or prod."
  }
}

variable "region" {
  description = "AWS region."
  type        = string
  default     = "us-east-1"
}

variable "instance_type" {
  description = "EC2 instance type (t3.micro / t4g.micro are Free Tier eligible depending on account)."
  type        = string
  default     = "t3.micro"
}

variable "architecture" {
  description = "CPU architecture of the instance type: x86_64 or arm64 (t4g.* is arm64)."
  type        = string
  default     = "x86_64"

  validation {
    condition     = contains(["x86_64", "arm64"], var.architecture)
    error_message = "architecture must be x86_64 or arm64."
  }
}

variable "image" {
  description = "Container image to run on first boot, e.g. ghcr.io/rakibwdev/devops-task:1.0.0 (must be pullable by the instance)."
  type        = string
}

variable "app_port" {
  description = "Port exposed by the security group and the container."
  type        = number
  default     = 8080
}

variable "allowed_cidrs" {
  description = "CIDR blocks allowed to reach the app port. Restrict this in production."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "log_level" {
  description = "LOG_LEVEL passed to the app."
  type        = string
  default     = "INFO"
}

variable "log_retention_days" {
  description = "CloudWatch Logs retention."
  type        = number
  default     = 7
}

variable "root_volume_size" {
  description = "Root EBS volume size in GiB."
  type        = number
  default     = 8
}

# ---- GitHub Actions OIDC (optional) ----
variable "enable_github_deploy_role" {
  description = "Create an IAM role GitHub Actions can assume via OIDC to deploy over SSM."
  type        = bool
  default     = false
}

variable "create_github_oidc_provider" {
  description = "Create the account-wide GitHub OIDC provider. Only ONE environment per account should set this true."
  type        = bool
  default     = false
}

variable "github_repo" {
  description = "GitHub repository allowed to assume the deploy role, as owner/name."
  type        = string
  default     = ""
}
