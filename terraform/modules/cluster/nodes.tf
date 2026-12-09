# k3s-on-autoscaled-vms: one server + an Auto Scaling group of agents over two zones.
locals {
  # Startup script = settings (no secrets) + shared parts + role part
  user_data = {
    for role in ["k3s-server", "k3s-agent"] : role => join("\n", [
      "#!/bin/bash",
      "cat > /etc/platform.env <<'ENV'",
      "PREFIX=${var.prefix}",
      "REGION=${var.region}",
      "BUCKET=${var.bucket}",
      "ECR_URL=${var.ecr_repository_url}",
      "SERVER_IP=${var.server_ip}",
      "DB_IP_A=${var.db_ips["postgres-a"]}",
      "DB_IP_B=${var.db_ips["postgres-b"]}",
      "CLICKHOUSE_IP=${var.db_ips["clickhouse"]}",
      "K3S_VERSION=${var.k3s_version}",
      "ARCH=arm64",
      "ENV",
      "cat > /usr/local/share/traefik-config.yaml <<'YAML'",
      file("${var.repo_root}/k8s/boot/traefik-config.yaml"),
      "YAML",
      file("${var.repo_root}/startup/common.sh"),
      file("${var.repo_root}/startup/k3s-common.sh"),
      file("${var.repo_root}/startup/${role}.sh"),
    ])
  }
}

resource "aws_launch_template" "this" {
  for_each      = local.user_data
  name          = "${var.prefix}-${each.key}"
  image_id      = var.ami_id
  instance_type = var.instance_type
  user_data     = base64gzip(each.value) # cloud-init unpacks gzip; the limit is 16 KB
  # The server gets its group below, next to its fixed address: EC2 refuses a mix of the two.
  vpc_security_group_ids = each.key == "k3s-agent" ? [var.security_group_ids["k3s"]] : null

  iam_instance_profile {
    name = var.instance_profiles[each.key]
  }

  # Hop limit 2: pods (one network hop further) use the node role for S3 and CloudWatch Logs.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 2
  }

  monitoring {
    enabled = each.key == "k3s-agent" # 1-minute CPU metrics for scaling
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size = 12
      volume_type = "gp3"
      encrypted   = true
    }
  }

  dynamic "tag_specifications" {
    for_each = ["instance", "volume"]
    content {
      resource_type = tag_specifications.value
      tags          = { Name = "${var.prefix}-${each.key}", Project = var.prefix }
    }
  }
}

resource "aws_instance" "server" {
  subnet_id              = var.app_subnet_ids[0]
  private_ip             = var.server_ip
  vpc_security_group_ids = [var.security_group_ids["k3s"]]
  launch_template {
    id      = aws_launch_template.this["k3s-server"].id
    version = "$Latest"
  }
  tags = { Name = "${var.prefix}-k3s-server" }
  lifecycle {
    # Replace on purpose, not because a new AMI came out. user_data comes from the template.
    ignore_changes = [launch_template, user_data]
  }
}

resource "aws_autoscaling_group" "agents" {
  name                = "${var.prefix}-agents"
  vpc_zone_identifier = var.app_subnet_ids
  min_size            = var.agents.min
  max_size            = var.agents.max
  target_group_arns   = [aws_lb_target_group.ingress.arn]

  # "EC2", not "ELB": the ALB checks /readyz, which is red when the DATABASE is down.
  # With "ELB" a database outage would make the group terminate healthy nodes in a loop.
  health_check_type       = "EC2"
  default_instance_warmup = 180
  enabled_metrics         = ["GroupInServiceInstances", "GroupDesiredCapacity"]

  launch_template {
    id      = aws_launch_template.this["k3s-agent"].id
    version = "$Latest"
  }

  tag {
    key                 = "Project"
    value               = var.prefix
    propagate_at_launch = true
  }

  lifecycle {
    ignore_changes = [min_size, desired_capacity] # changed by the schedule below
  }
  depends_on = [aws_instance.server]
}

# ---------- Node scaling for "scheduled-peaks": schedule first, target tracking as a safety net ----------
resource "aws_autoscaling_schedule" "peak" {
  for_each = {
    start = { cron = var.peak.nodes_up, size = var.agents.peak }
    end   = { cron = var.peak.nodes_down, size = var.agents.min }
  }
  scheduled_action_name  = "${var.prefix}-peak-${each.key}"
  autoscaling_group_name = aws_autoscaling_group.agents.name
  recurrence             = each.value.cron
  time_zone              = var.peak.time_zone
  min_size               = each.value.size
  desired_capacity       = each.value.size
  max_size               = var.agents.max
}

resource "aws_autoscaling_policy" "cpu" {
  name                   = "${var.prefix}-cpu-target"
  autoscaling_group_name = aws_autoscaling_group.agents.name
  policy_type            = "TargetTrackingScaling"
  target_tracking_configuration {
    target_value = var.node_cpu_target
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }
  }
}

# ---------- The only command CI may run on the server ----------
resource "aws_ssm_document" "deploy" {
  name            = "${var.prefix}-deploy"
  document_type   = "Command"
  document_format = "JSON"
  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Deploy a git SHA to the cluster, or roll back"
    parameters = {
      Action = { type = "String", allowedValues = ["deploy", "rollback"] }
      Tag    = { type = "String", default = "none", allowedPattern = "^([0-9a-f]{40}|none)$" }
    }
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "deploy"
      inputs = {
        timeoutSeconds = "600"
        runCommand     = ["/usr/local/sbin/platform-deploy {{ Action }} {{ Tag }}"]
      }
    }]
  })
}
