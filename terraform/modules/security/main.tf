# Secrets (SSM Parameter Store) and one least-privilege IAM role per kind of server.
data "aws_caller_identity" "current" {}

# ---------- Secrets ----------
# "ephemeral" + "value_wo" (write-only): Terraform generates the value and sends it to AWS,
# but never saves it in the state file. Raise secrets_version to generate new values.
locals {
  secrets = toset([
    "db_admin", "db_app_rw", "db_app_ro", "db_replicator",
    "secret_key", "clickhouse_analytics", "k3s_agent_token", "grafana_admin",
  ])
}

ephemeral "random_password" "this" {
  for_each    = local.secrets
  length      = var.secret_length
  special     = var.password_require_symbol
  min_lower   = 2
  min_upper   = 2
  min_numeric = 2
}

resource "aws_ssm_parameter" "secret" {
  for_each         = local.secrets
  name             = "/${var.prefix}/secret/${each.key}"
  type             = "SecureString"
  value_wo         = ephemeral.random_password.this[each.key].result
  value_wo_version = var.secrets_version

  lifecycle {
    precondition {
      condition     = var.secret_length >= max(32, var.password_min_length)
      error_message = "Secrets must be at least 32 characters (SECRET_KEY) and satisfy password_min_length."
    }
  }
}

# Not a secret: the address of the current PostgreSQL primary. The failover script changes it.
resource "aws_ssm_parameter" "db_primary_ip" {
  name  = "/${var.prefix}/config/db_primary_ip"
  type  = "String"
  value = var.initial_db_primary_ip
  lifecycle {
    ignore_changes = [value]
  }
}

# ---------- Roles ----------
locals {
  parameter_arn = "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter/${var.prefix}"

  # role => parameters it may read
  readable = {
    k3s-server = ["secret/db_app_rw", "secret/secret_key", "secret/clickhouse_analytics", "secret/k3s_agent_token", "secret/grafana_admin"]
    k3s-agent  = ["secret/k3s_agent_token"]
    postgres   = ["secret/db_admin", "secret/db_app_rw", "secret/db_app_ro", "secret/db_replicator", "config/db_primary_ip"]
    clickhouse = ["secret/clickhouse_analytics"]
  }

  # role => bucket prefix and allowed actions
  bucket_access = {
    k3s-server = { prefix = "deploy", actions = ["s3:GetObject"] }
    k3s-agent  = { prefix = "items", actions = ["s3:GetObject", "s3:PutObject"] }
    postgres   = { prefix = "backups", actions = ["s3:GetObject", "s3:PutObject"] }
  }
}

data "aws_iam_policy_document" "ec2_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "this" {
  for_each           = local.readable
  name               = "${var.prefix}-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.ec2_trust.json
}

resource "aws_iam_instance_profile" "this" {
  for_each = local.readable
  name     = "${var.prefix}-${each.key}"
  role     = aws_iam_role.this[each.key].name
}

data "aws_iam_policy_document" "this" {
  for_each = local.readable

  # Session Manager / Run Command. The AWS-managed AmazonSSMManagedInstanceCore policy is NOT
  # used on purpose: it also allows ssm:GetParameter on "*", i.e. reading every secret.
  statement {
    sid = "RemoteAccessWithoutSsh"
    actions = [
      "ssm:UpdateInstanceInformation",
      "ssmmessages:CreateControlChannel", "ssmmessages:CreateDataChannel",
      "ssmmessages:OpenControlChannel", "ssmmessages:OpenDataChannel",
      "ec2messages:AcknowledgeMessage", "ec2messages:DeleteMessage", "ec2messages:FailMessage",
      "ec2messages:GetEndpoint", "ec2messages:GetMessages", "ec2messages:SendReply",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "ReadOwnParameters"
    actions   = ["ssm:GetParameter"]
    resources = [for name in each.value : "${local.parameter_arn}/${name}"]
  }

  statement {
    sid       = "ShipLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
    resources = ["arn:aws:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:/${var.prefix}/*"]
  }

  dynamic "statement" {
    for_each = contains(keys(local.bucket_access), each.key) ? [local.bucket_access[each.key]] : []
    content {
      sid       = "OwnBucketPrefix"
      actions   = statement.value.actions
      resources = ["${var.bucket_arn}/${statement.value.prefix}/*"]
    }
  }

  dynamic "statement" {
    for_each = contains(keys(local.bucket_access), each.key) ? [1] : []
    content {
      sid       = "ListBucket" # also needed by HeadBucket in /readyz
      actions   = ["s3:ListBucket"]
      resources = [var.bucket_arn]
    }
  }

  dynamic "statement" {
    for_each = each.key == "k3s-agent" ? [1] : []
    content {
      sid       = "RegistryLogin"
      actions   = ["ecr:GetAuthorizationToken"]
      resources = ["*"] # no resource-level permissions for this action
    }
  }

  dynamic "statement" {
    for_each = each.key == "k3s-agent" ? [1] : []
    content {
      sid       = "PullOwnImage"
      actions   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:BatchCheckLayerAvailability"]
      resources = [var.ecr_repository_arn]
    }
  }

  dynamic "statement" {
    for_each = each.key == "k3s-server" ? [1] : []
    content {
      sid       = "FindTerminatedNodes"
      actions   = ["ec2:DescribeInstances"]
      resources = ["*"] # read-only, no resource-level permissions
    }
  }

  dynamic "statement" {
    for_each = contains(["postgres", "clickhouse"], each.key) ? [1] : []
    content {
      sid       = "PublishDatabaseMetrics"
      actions   = ["cloudwatch:PutMetricData"]
      resources = ["*"]
      condition {
        test     = "StringEquals"
        variable = "cloudwatch:namespace"
        values   = [var.prefix]
      }
    }
  }
}

resource "aws_iam_role_policy" "this" {
  for_each = local.readable
  name     = "least-privilege"
  role     = aws_iam_role.this[each.key].id
  policy   = data.aws_iam_policy_document.this[each.key].json
}
