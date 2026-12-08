locals {
  name = "${var.project}-${var.environment}"
}

# ---------------- Networking (default VPC keeps it free: no NAT gateway, no ALB) ----------------
data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-${var.architecture}"
}

# Only the app port is open. No SSH: shell access goes through SSM Session Manager.
resource "aws_security_group" "app" {
  name_prefix = "${local.name}-"
  description = "App access for ${local.name}"
  vpc_id      = data.aws_vpc.default.id

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "app" {
  for_each = toset(var.allowed_cidrs)

  security_group_id = aws_security_group.app.id
  description       = "App port"
  ip_protocol       = "tcp"
  from_port         = var.app_port
  to_port           = var.app_port
  cidr_ipv4         = each.value
}

# Egress is needed to pull images, reach SSM and CloudWatch.
resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.app.id
  description       = "Outbound"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

# ---------------- Logs ----------------
resource "aws_cloudwatch_log_group" "app" {
  name              = "/${var.project}/${var.environment}/app"
  retention_in_days = var.log_retention_days
}

# ---------------- Compute ----------------
resource "aws_instance" "app" {
  ami                         = nonsensitive(data.aws_ssm_parameter.al2023.value)
  instance_type               = var.instance_type
  subnet_id                   = data.aws_subnets.default.ids[0]
  vpc_security_group_ids      = [aws_security_group.app.id]
  iam_instance_profile        = aws_iam_instance_profile.app.name
  associate_public_ip_address = true

  metadata_options {
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = var.root_volume_size
    encrypted   = true
  }

  user_data = templatefile("${path.module}/user_data.sh.tpl", {
    environment   = var.environment
    log_level     = var.log_level
    region        = var.region
    log_group     = aws_cloudwatch_log_group.app.name
    image         = var.image
    deploy_script = file("${path.module}/../scripts/deploy.sh")
  })

  # Changing user data must not silently replace the instance; deployments go through CI/CD.
  user_data_replace_on_change = false

  tags = {
    Name = local.name
  }

  lifecycle {
    ignore_changes = [ami, user_data]
  }
}
