environment        = "prod"
region             = "us-east-1"
instance_type      = "t3.small"
architecture       = "x86_64"
log_level          = "INFO"
log_retention_days = 30
image              = "ghcr.io/rakibwdev/devops-task:1.0.0"
allowed_cidrs      = ["0.0.0.0/0"] # TODO: restrict, or put an ALB/CloudFront in front

enable_github_deploy_role   = true
create_github_oidc_provider = false # already created by the staging state
github_repo                 = "rakibwdev/devops-task"
