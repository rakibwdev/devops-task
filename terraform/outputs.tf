output "instance_id" {
  value = aws_instance.app.id
}

output "public_ip" {
  value = aws_instance.app.public_ip
}

output "app_url" {
  value = "http://${aws_instance.app.public_ip}:${var.app_port}"
}

output "log_group" {
  value = aws_cloudwatch_log_group.app.name
}

output "github_deploy_role_arn" {
  description = "Store this as the AWS_ROLE_ARN secret in GitHub."
  value       = var.enable_github_deploy_role ? aws_iam_role.github_deploy[0].arn : null
}
