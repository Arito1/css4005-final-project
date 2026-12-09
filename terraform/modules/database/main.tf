# Self-hosted databases on VMs: PostgreSQL primary (zone a) + replica (zone b), ClickHouse (zone a).
locals {
  servers = {
    postgres-a = { role = "postgres", zone = 0, type = "t4g.micro" }
    postgres-b = { role = "postgres", zone = 1, type = "t4g.micro" }
    clickhouse = { role = "clickhouse", zone = 0, type = "t4g.small" }
  }

  # Startup script = settings (no secrets) + shared part + role part
  user_data = {
    for name, s in local.servers : name => join("\n", [
      "#!/bin/bash",
      "cat > /etc/platform.env <<'ENV'",
      "PREFIX=${var.prefix}",
      "REGION=${var.region}",
      "BUCKET=${var.bucket}",
      "MY_IP=${var.private_ips[name]}",
      "DATA_DISK=/dev/sdf",
      "VPC_CIDR=${var.vpc_cidr}",
      "APP_CIDRS='${join(" ", var.cidrs.app)}'",
      "DB_CIDRS='${join(" ", var.cidrs.db)}'",
      "PASSWORD_MIN_LENGTH=${var.password_min_length}",
      "ENV",
      "cat > /usr/local/share/postgres_init.sql <<'SQL'",
      file("${var.repo_root}/app/sql/postgres_init.sql"),
      "SQL",
      file("${var.repo_root}/startup/common.sh"),
      file("${var.repo_root}/startup/${s.role}.sh"),
    ])
  }
}

resource "aws_launch_template" "this" {
  for_each      = local.servers
  name          = "${var.prefix}-${each.key}"
  image_id      = var.ami_id
  instance_type = each.value.type
  user_data     = base64gzip(local.user_data[each.key]) # cloud-init unpacks gzip; the limit is 16 KB

  iam_instance_profile {
    name = var.instance_profiles[each.value.role]
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 1
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size = 8
      volume_type = "gp3"
      encrypted   = true
    }
  }

  tag_specifications {
    resource_type = "volume"
    tags          = { Name = "${var.prefix}-${each.key}-os", Project = var.prefix }
  }
}

resource "aws_instance" "this" {
  for_each   = local.servers
  subnet_id  = var.subnet_ids[each.value.zone]
  private_ip = var.private_ips[each.key]
  # Here and not in the launch template: EC2 refuses a fixed address with a template-level group.
  vpc_security_group_ids = [var.security_group_ids[each.value.role]]

  launch_template {
    id      = aws_launch_template.this[each.key].id
    version = "$Latest"
  }

  tags = { Name = "${var.prefix}-${each.key}" }

  # A newer AMI must not silently replace a database. Patch on purpose, replica first:
  # terraform apply -replace='module.database.aws_instance.this["postgres-b"]'
  lifecycle {
    ignore_changes = [launch_template, user_data] # user_data comes from the template
  }
}

# Data lives on its own disk: the VM can be replaced, the data stays.
resource "aws_ebs_volume" "data" {
  for_each          = local.servers
  availability_zone = var.zones[each.value.zone]
  size              = 10
  type              = "gp3"
  encrypted         = true
  tags              = { Name = "${var.prefix}-${each.key}-data", Snapshot = var.prefix }
}

resource "aws_volume_attachment" "data" {
  for_each                       = local.servers
  device_name                    = "/dev/sdf"
  volume_id                      = aws_ebs_volume.data[each.key].id
  instance_id                    = aws_instance.this[each.key].id
  stop_instance_before_detaching = true
}

# ---------- Hourly snapshots of the data disks, kept for my variant's retention ----------
data "aws_iam_policy_document" "dlm_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["dlm.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "dlm" {
  name               = "${var.prefix}-snapshots"
  assume_role_policy = data.aws_iam_policy_document.dlm_trust.json
}

resource "aws_iam_role_policy_attachment" "dlm" {
  role       = aws_iam_role.dlm.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSDataLifecycleManagerServiceRole"
}

resource "aws_dlm_lifecycle_policy" "data" {
  description        = "${var.prefix} hourly snapshots of database disks"
  execution_role_arn = aws_iam_role.dlm.arn
  policy_details {
    resource_types = ["VOLUME"]
    target_tags    = { Snapshot = var.prefix }
    schedule {
      name      = "hourly"
      copy_tags = true
      create_rule {
        interval      = 1
        interval_unit = "HOURS"
      }
      retain_rule {
        interval      = var.backup_retention_days
        interval_unit = "DAYS"
      }
    }
  }
  tags = { Name = "${var.prefix}-snapshots" }
}

output "instance_ids" {
  value = { for k, i in aws_instance.this : k => i.id }
}
