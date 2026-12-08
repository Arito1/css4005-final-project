# My personal variant (CSS4005). There are no secrets here, so this file is committed.
theme                   = "Art exhibitions" # APP_NAME in k8s/app/app.yaml
resource_prefix         = "ci-artur-sapashev-7260"
vpc_cidr                = "10.21.0.0/16"
traffic_pattern         = "scheduled-peaks" # aws_autoscaling_schedule + k8s/app/peak.yaml
rpo_minutes             = 15                # replica: seconds; pg_dump: every 10 minutes
rto_minutes             = 60
monthly_budget_usd      = 15 # the budget itself is in terraform/bootstrap
db_engine               = "postgresql"
clickhouse_required     = true
cluster                 = "k3s-on-autoscaled-vms"
hpa_cpu_target          = 50 # k8s/app/app.yaml
password_min_length     = 12
password_require_symbol = false
alert_cpu_pct           = 70
alert_5xx_per_min       = 10
backup_retention_days   = 14
