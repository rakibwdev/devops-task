environment        = "staging"
region             = "us-east-1"
instance_type      = "t3.micro"
architecture       = "x86_64"
log_level          = "DEBUG"
log_retention_days = 7
image              = "ghcr.io/rakibwdev/devops-task:1.0.0"

# GitHub OIDC (create the provider in ONE environment per account)
enable_github_deploy_role   = true
create_github_oidc_provider = true
github_repo                 = "rakibwdev/devops-task"
