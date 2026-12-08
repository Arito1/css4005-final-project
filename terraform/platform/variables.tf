# ---------- Variant: values are in terraform.tfvars ----------
# Some values are applied outside this Terraform root (Kubernetes manifests, the budget).
# They are still listed here so the whole variant is in one place;
# tests/test_variant.py fails if the two places disagree.
variable "theme" { type = string }
variable "resource_prefix" { type = string }
variable "vpc_cidr" { type = string }
variable "traffic_pattern" { type = string }
variable "rpo_minutes" { type = number }
variable "rto_minutes" { type = number }
variable "monthly_budget_usd" { type = number }
variable "db_engine" { type = string }
variable "clickhouse_required" { type = bool }
variable "cluster" { type = string }
variable "hpa_cpu_target" { type = number }
variable "password_min_length" { type = number }
variable "password_require_symbol" { type = bool }
variable "alert_cpu_pct" { type = number }
variable "alert_5xx_per_min" { type = number }
variable "backup_retention_days" { type = number }

# ---------- My own choices ----------
variable "alert_email" {
  type        = string
  description = "Receives alarms. Pass it as TF_VAR_alert_email, do not commit it."
}

variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "secrets_version" {
  type        = number
  default     = 1
  description = "Raise by one to generate new values for all secrets"
}

variable "k3s_version" {
  type    = string
  default = "v1.35.11+k3s1"
}

# 2 vCPU each. With 4 agents the platform uses 16 vCPU, a common limit of new AWS accounts.
variable "agents" {
  type    = object({ min = number, peak = number, max = number })
  default = { min = 2, peak = 3, max = 4 }
}

# Exhibition openings are in the evening, so the daily peak is 18:00-21:00 Almaty time.
variable "peak" {
  type    = object({ time_zone = string, nodes_up = string, nodes_down = string })
  default = { time_zone = "Asia/Almaty", nodes_up = "45 17 * * *", nodes_down = "10 21 * * *" }
}
