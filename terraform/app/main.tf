locals {
  name = "${var.project}-${var.environment}"
}

data "aws_partition" "current" {}

data "aws_ecr_repository" "app" {
  name = var.ecr_repository_name
}

# Latest Amazon Linux 2023 AMI from the public SSM parameter - no hard-coded
# AMI IDs that differ per region and go stale.
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-${var.architecture}"
}

locals {
  deploy_env = <<-EOT
    AWS_REGION=${var.region}
    REGISTRY=${split("/", data.aws_ecr_repository.app.repository_url)[0]}
    IMAGE_REPO=${data.aws_ecr_repository.app.repository_url}
    LOG_GROUP=${aws_cloudwatch_log_group.app.name}
    APP_ENV=${var.environment}
    LOG_LEVEL=${var.log_level}
    CONTAINER_MEMORY=${var.container_memory}
    HOST_PORT=80
  EOT
}

data "cloudinit_config" "app" {
  gzip          = true # health script + deploy script exceed the 16 KB raw limit otherwise
  base64_encode = true

  part {
    content_type = "text/x-shellscript"
    content = templatefile("${path.module}/files/user_data.sh.tftpl", {
      deploy_env_b64    = base64encode(local.deploy_env)
      deploy_script_b64 = base64encode(file("${path.module}/files/deploy-app.sh"))
      health_script_b64 = base64encode(file("${path.module}/../../scripts/system_health.sh"))
      health_service    = base64encode(file("${path.module}/../../scripts/systemd/system-health.service"))
      health_timer      = base64encode(file("${path.module}/../../scripts/systemd/system-health.timer"))
      image_tag         = var.image_tag
    })
  }
}

resource "aws_instance" "app" {
  ami                    = data.aws_ssm_parameter.al2023.insecure_value
  instance_type          = var.instance_type
  subnet_id              = local.subnet_id
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.instance.name
  user_data_base64       = data.cloudinit_config.app.rendered
  monitoring             = false # 5-min basic metrics are free; detailed costs extra

  metadata_options {
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 1          # containers (one extra hop) can't reach IMDS / steal role creds
    http_endpoint               = "enabled"
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size_gb
    encrypted             = true
    delete_on_termination = true
  }

  tags = {
    Name = local.name
    Role = "app"
  }

  lifecycle {
    # New AMI releases and image tags must not force a replacement on every
    # plan - patching is done by rebuilding deliberately, deploys by CI.
    ignore_changes = [ami, user_data_base64]
  }
}

resource "aws_eip" "app" {
  count    = var.enable_elastic_ip ? 1 : 0
  domain   = "vpc"
  instance = aws_instance.app.id
  tags     = { Name = local.name }
}

resource "aws_cloudwatch_metric_alarm" "auto_recover" {
  count = var.enable_auto_recovery ? 1 : 0

  alarm_name          = "${local.name}-auto-recover"
  alarm_description   = "Recover the instance onto healthy hardware if the system status check fails."
  namespace           = "AWS/EC2"
  metric_name         = "StatusCheckFailed_System"
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 2
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  dimensions          = { InstanceId = aws_instance.app.id }
  alarm_actions       = ["arn:${data.aws_partition.current.partition}:automate:${var.region}:ec2:recover"]
}
