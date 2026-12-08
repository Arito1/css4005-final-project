# CloudWatch: logs, e-mail alerts and the infrastructure dashboard.
# App and pod metrics live in Prometheus + Grafana inside the cluster (k8s/monitoring).
resource "aws_cloudwatch_log_group" "this" {
  for_each          = toset(["pods", "db"])
  name              = "/${var.prefix}/${each.key}"
  retention_in_days = 7
}

# Follow one request from Traefik (behind the ALB) to the app. Replace the id and run.
resource "aws_cloudwatch_query_definition" "request_id" {
  name            = "${var.prefix}/follow-request-id"
  log_group_names = [aws_cloudwatch_log_group.this["pods"].name]
  query_string    = <<-EOT
    fields @timestamp, @logStream, @message
    | filter @message like /REPLACE-WITH-REQUEST-ID/
    | sort @timestamp asc
  EOT
}

resource "aws_sns_topic" "alerts" {
  name = "${var.prefix}-alerts"
}

resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

locals {
  target = { LoadBalancer = var.alb_arn_suffix, TargetGroup = var.target_group_arn_suffix }

  alarms = {
    node-cpu = {
      text      = "Agent CPU above ${var.alert_cpu_pct}% for 2 minutes"
      namespace = "AWS/EC2"
      metric    = "CPUUtilization"
      dims      = { AutoScalingGroupName = var.agents_asg_name }
      stat      = "Average"
      threshold = var.alert_cpu_pct
      periods   = 2
      missing   = "notBreaching"
    }
    unhealthy-nodes = {
      text      = "A node fails the /readyz check behind the ALB"
      namespace = "AWS/ApplicationELB"
      metric    = "UnHealthyHostCount"
      dims      = local.target
      stat      = "Maximum"
      threshold = 0
      periods   = 2
      missing   = "notBreaching"
    }
    p95-latency = {
      text      = "95% of requests should be faster than 1 second"
      namespace = "AWS/ApplicationELB"
      metric    = "TargetResponseTime"
      dims      = local.target
      stat      = "p95"
      threshold = 1
      periods   = 3
      missing   = "notBreaching"
    }
    replication-lag = {
      text      = "Replica is more than 60 s behind or disconnected (RPO is 15 min)"
      namespace = var.prefix
      metric    = "ReplicationLagSeconds"
      dims      = {}
      stat      = "Maximum"
      threshold = 60
      periods   = 5
      missing   = "breaching"
    }
    db-disk-a = {
      text      = "PostgreSQL data disk A above 80%"
      namespace = var.prefix
      metric    = "DiskUsedPercent"
      dims      = { Host = var.db_ips["postgres-a"] }
      stat      = "Maximum"
      threshold = 80
      periods   = 3
      missing   = "missing"
    }
    db-disk-b = {
      text      = "PostgreSQL data disk B above 80%"
      namespace = var.prefix
      metric    = "DiskUsedPercent"
      dims      = { Host = var.db_ips["postgres-b"] }
      stat      = "Maximum"
      threshold = 80
      periods   = 3
      missing   = "missing"
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "this" {
  for_each            = local.alarms
  alarm_name          = "${var.prefix}-${each.key}"
  alarm_description   = each.value.text
  namespace           = each.value.namespace
  metric_name         = each.value.metric
  dimensions          = each.value.dims
  statistic           = each.value.stat == "p95" ? null : each.value.stat
  extended_statistic  = each.value.stat == "p95" ? "p95" : null
  comparison_operator = "GreaterThanThreshold"
  threshold           = each.value.threshold
  period              = 60
  evaluation_periods  = each.value.periods
  treat_missing_data  = each.value.missing
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
}

# 5xx per minute = errors from the app + errors from the ALB itself (no healthy target)
resource "aws_cloudwatch_metric_alarm" "http_5xx" {
  alarm_name          = "${var.prefix}-5xx"
  alarm_description   = "More than ${var.alert_5xx_per_min} HTTP 5xx answers in one minute"
  comparison_operator = "GreaterThanThreshold"
  threshold           = var.alert_5xx_per_min
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]

  metric_query {
    id          = "total"
    expression  = "FILL(app, 0) + FILL(alb, 0)"
    label       = "5xx per minute"
    return_data = true
  }

  dynamic "metric_query" {
    for_each = { app = "HTTPCode_Target_5XX_Count", alb = "HTTPCode_ELB_5XX_Count" }
    content {
      id = metric_query.key
      metric {
        namespace   = "AWS/ApplicationELB"
        metric_name = metric_query.value
        dimensions  = { LoadBalancer = var.alb_arn_suffix }
        period      = 60
        stat        = "Sum"
      }
    }
  }
}

locals {
  lb  = ["LoadBalancer", var.alb_arn_suffix]
  asg = ["AutoScalingGroupName", var.agents_asg_name]
  widgets = [
    { title = "ALB requests per minute", stat = "Sum", metrics = [concat(["AWS/ApplicationELB", "RequestCount"], local.lb)] },
    { title = "ALB 5xx per minute", stat = "Sum", metrics = [
      concat(["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count"], local.lb),
      concat(["AWS/ApplicationELB", "HTTPCode_ELB_5XX_Count"], local.lb),
    ] },
    { title = "ALB p95 latency, seconds", stat = "p95", metrics = [concat(["AWS/ApplicationELB", "TargetResponseTime"], local.lb)] },
    { title = "Agent CPU, %", stat = "Average", metrics = [concat(["AWS/EC2", "CPUUtilization"], local.asg)] },
    { title = "Agent nodes", stat = "Average", metrics = [
      concat(["AWS/AutoScaling", "GroupDesiredCapacity"], local.asg),
      concat(["AWS/AutoScaling", "GroupInServiceInstances"], local.asg),
    ] },
    { title = "PostgreSQL replication lag, seconds", stat = "Maximum", metrics = [[var.prefix, "ReplicationLagSeconds"]] },
    { title = "PostgreSQL connections", stat = "Maximum", metrics = [[var.prefix, "Connections"]] },
    { title = "PostgreSQL disk used, %", stat = "Maximum", metrics = [
      [var.prefix, "DiskUsedPercent", "Host", var.db_ips["postgres-a"]],
      [var.prefix, "DiskUsedPercent", "Host", var.db_ips["postgres-b"]],
    ] },
  ]
}

resource "aws_cloudwatch_dashboard" "this" {
  dashboard_name = var.prefix
  dashboard_body = jsonencode({
    widgets = [for i, w in local.widgets : {
      type       = "metric"
      x          = (i % 3) * 8
      y          = floor(i / 3) * 6
      width      = 8
      height     = 6
      properties = { title = w.title, stat = w.stat, period = 60, region = var.region, metrics = w.metrics }
    }]
  })
}
