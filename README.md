# Art exhibitions: a production-style cloud platform on AWS

CSS4005 Cloud Infrastructure Construction, final project. A small exhibition catalogue (FastAPI) and everything it needs in production: network, Kubernetes, a self-hosted database with a replica, secrets, CI/CD, monitoring, backups and rehearsed failures. All of it is code.

![Architecture](docs/architecture.png)

- **Network:** 3 tiers in 2 zones. Only the load balancer is open to the internet.
- **App:** k3s on an Auto Scaling group, 2 to 12 pods, extra nodes and pods before the evening peak.
- **Data:** PostgreSQL 18 primary and replica on VMs, ClickHouse for analytics, S3 for files.
- **Security:** no SSH, no AWS keys on servers or in GitHub, secrets outside git, images and Terraform state.
- **Why it is built this way:** [docs/ADR.md](docs/ADR.md). Full report: [REPORT.md](REPORT.md).

## Repository

```
app/                  the service; app/sql/postgres_init.sql creates roles and the schema
startup/              boot scripts: common.sh runs on every server, then one file per role
terraform/bootstrap   run once: state bucket, image registry, CI role, budget alert
terraform/platform    the platform; my variant is in terraform.tfvars
terraform/modules     network, security, storage, database, cluster, monitoring
k8s/                  app, scheduled peak, Prometheus, Grafana, Fluent Bit
scripts/              deploy, drills, evidence, teardown
load/peak.js          k6 load test
tests/                app tests, password policy and "is my variant applied" tests
```

## Run locally

```bash
cp .env.example .env
docker compose up --build   # http://localhost:8000
```

## Deploy to AWS

Needs Terraform 1.11+, AWS CLI v2 and an AWS sign-in with administrator rights. On Windows use Git Bash. The platform costs about $0.20 per hour, so delete it after use.

```bash
export AWS_REGION=eu-central-1
export TF_VAR_alert_email=you@example.com TF_VAR_github_owner=<your GitHub user>

# 1. once
terraform -chdir=terraform/bootstrap init
terraform -chdir=terraform/bootstrap apply
# GitHub -> Settings -> Secrets and variables -> Actions -> Variables:
#   AWS_ROLE_ARN = ci_role_arn from the output

# 2. the platform, about 5 minutes; then confirm the e-mail from AWS Notifications
terraform -chdir=terraform/platform init
terraform -chdir=terraform/platform apply

# 3. set the GitHub variable DEPLOY_ENABLED = true and run the "ci" workflow on main
bash scripts/seed.sh
terraform -chdir=terraform/platform output url
```

If another project in the account already owns the GitHub OIDC provider, run `export TF_VAR_create_github_oidc=false` before step 1. Do not import it: destroying this project would then break the other one.

## Operate

| Task | Command |
|---|---|
| Shell on a server | `aws ssm start-session --target <instance id>` |
| Grafana on localhost:3000 | `bash scripts/grafana.sh` |
| Collect evidence for the report | `bash scripts/evidence.sh` |
| Roll back | run the `ci` workflow with action `rollback`, or `bash scripts/deploy.sh rollback` |
| Database failover drill, then rejoin | `bash scripts/drill-db-failover.sh`, `bash scripts/db-rejoin.sh` |
| Zone failure drill, then restore | `bash scripts/drill-zone.sh`, `bash scripts/drill-zone.sh restore` |
| Load test | `docker run --rm -i -e URL=https://<alb> grafana/k6:1.4.0 run --insecure-skip-tls-verify - < load/peak.js` |
| Delete everything | set `DEPLOY_ENABLED` to `false`, then `bash scripts/teardown.sh` |

## What I learned

Rehearsing in Docker before paying for AWS found two bugs that code review had missed. Without a locale at boot, `initdb` made an SQL_ASCII database that the Python driver could not use. And a git SHA made only of digits turned into a number in YAML and broke the deployment.

Based on the course template [weeebdev-edu/css4005-final-project](https://github.com/weeebdev-edu/css4005-final-project).
