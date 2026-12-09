# CSS4005 Final Project Report

## 0. Cover

| | |
|---|---|
| Student | Artur Sapashev (ID is in the PDF) |
| Course / stream | CSS4005-ENG-2 |
| Track | AWS, own account |
| Region / zones | eu-central-1, zones eu-central-1a and eu-central-1b |
| Repository | <https://github.com/Arito1/css4005-final-project> |
| Demo video | <https://drive.google.com/file/d/1AewWOU5XoUVjw2QmXHcl-A4mick4LY6T/view?usp=sharing> |
| Submission date | 9 December 2026 |

## 1. Variant applied

All values are in [terraform.tfvars](terraform/platform/terraform.tfvars). [tests/test_variant.py](tests/test_variant.py) fails in CI if the Kubernetes files or the budget do not match them.

| Field | My value | Where it is applied |
|---|---|---|
| theme | Art exhibitions | `APP_NAME` in [k8s/app/app.yaml](k8s/app/app.yaml); items are exhibitions ([scripts/seed.sh](scripts/seed.sh)) |
| resource_prefix | ci-artur-sapashev-7260 | every resource name, `Project` tag (provider `default_tags`) |
| vpc_cidr | 10.21.0.0/16 | [modules/network](terraform/modules/network/main.tf) |
| traffic_pattern | scheduled-peaks | `aws_autoscaling_schedule` in [nodes.tf](terraform/modules/cluster/nodes.tf), [k8s/app/peak.yaml](k8s/app/peak.yaml), [load/peak.js](load/peak.js) |
| rpo | 15 min | streaming replica; `pg_dump` every 10 minutes ([startup/postgres.sh](startup/postgres.sh)) |
| rto | 1 h | failover and restore drills, section 7 |
| monthly_budget_usd | 15 | `aws_budgets_budget` in [bootstrap](terraform/bootstrap/main.tf), alerts at 50, 80 and 100% |
| db_engine | postgresql | PostgreSQL 18, primary + replica |
| clickhouse_required | yes | ClickHouse server in the db tier, `CLICKHOUSE_URL` |
| cluster | k3s-on-autoscaled-vms | [modules/cluster/nodes.tf](terraform/modules/cluster/nodes.tf) |
| hpa_cpu_target | 50 | HorizontalPodAutoscaler in [k8s/app/app.yaml](k8s/app/app.yaml) |
| password_min_length | 12 | PostgreSQL `passwordcheck`, app checker, CI test |
| password_require_symbol | no | same three places |
| alert_cpu_pct | 70 | alarm `node-cpu`; node scaling target is 60, so scaling starts first (12 seconds before the alarm in the 600 rps test) |
| alert_5xx_per_min | 10 | alarm `5xx` |
| backup_retention_days | 14 | snapshot policy and S3 lifecycle rule for `backups/` |

![EC2 instances](evidence/cloud/screens/01-ec2-instances.png)

## 2. Architecture

### 2.1 Diagram

![Architecture](docs/architecture.png)

### 2.2 Shared responsibility

| AWS does | I do |
|---|---|
| Data centres, hardware, hypervisor, disk replacement | Choice of region and zones, VPC, routes, firewall rules |
| ALB, NAT, S3, ECR, Parameter Store as running services | Their configuration: TLS policy, public access block, lifecycle, IAM |
| Provides patched Amazon Linux images | Installing updates on my servers |
| EBS durability inside one zone | Snapshots, logical backups, restore tests |
| **With RDS, AWS would also do:** database patching, backups, failover, monitoring | **Self-hosted, all of that is my job:** see section 7 |

### 2.3 Architecture Decision Records

Six records in [docs/ADR.md](docs/ADR.md): one NAT gateway, Parameter Store, replication and failover, ingress path and health checks, TLS, ARM servers and a short-lived platform.

## 3. Networking

| Tier | Zone A | Zone B | Default route |
|---|---|---|---|
| public | 10.21.1.0/24 | 10.21.2.0/24 | internet gateway |
| app | 10.21.11.0/24 | 10.21.12.0/24 | NAT gateway (S3 through a gateway endpoint) |
| db | 10.21.21.0/24 | 10.21.22.0/24 | NAT gateway (S3 through a gateway endpoint) |

Inbound security group rules. Sources are security groups, not address ranges:

| To | From | Port | Why |
|---|---|---|---|
| alb | internet | 80, 443 | the public site; 80 only redirects to 443 |
| k3s | alb | 30080 | Traefik NodePort |
| k3s | k3s | 6443, 10250, 8472/udp | Kubernetes API, kubelet, pod network |
| postgres | k3s | 5432 | app to database |
| postgres | postgres | 5432 | streaming replication |
| clickhouse | k3s | 8123 | app to analytics |

Outbound: servers may open HTTPS (443) to the internet and the internal connections listed above, nothing else.

**Second layer.** The db subnets have their own network ACL. It denies everything from the public subnets and allows only 5432 and 8123 from the app subnets. If somebody opens a security group by mistake, the public tier still cannot reach the database.

**Evidence.**

- From my laptop, ports 5432 and 8123 of the databases are not reachable, and no server has a public address ([26-network-from-laptop.txt](evidence/cloud/26-network-from-laptop.txt)).
- From the public tier, both PostgreSQL servers are blocked. I opened CloudShell in subnet `public-eu-central-1a` with the `k3s` security group. The database security group allows that group, so it was the network ACL that stopped the connection.

  ![CloudShell in the public subnet](evidence/cloud/screens/07-public-tier-blocked.png)

- Route tables ([27-route-tables.txt](evidence/cloud/27-route-tables.txt)) and security group rules ([15-security-groups.txt](evidence/cloud/15-security-groups.txt)).

## 4. Compute, Linux and the Kubernetes cluster

**Templates.** Every server comes from a launch template. Its startup script is a settings block, [common.sh](startup/common.sh) and one role file from [startup/](startup). Nothing is done by hand.

**Hardening.** PostgreSQL, ClickHouse and the app run as their own non-root users. SSH is switched off and there are no SSH keys; access is through SSM Session Manager. Security updates are installed at boot and daily by `dnf-automatic`. Kernel updates come with a new image: I replace the replica first, then the primary. Instance metadata requires IMDSv2.

Evidence (`systemctl status`, `ss -tulpn`): [05-hardening-node.txt](evidence/cloud/05-hardening-node.txt), [06-hardening-db.txt](evidence/cloud/06-hardening-db.txt).

**Cluster.** One k3s server (10.21.11.10) and an Auto Scaling group of agents, at least 2, over both zones. An agent reads the join token from Parameter Store at boot. The token is an *agent* token: it cannot add another control-plane node. The server is tainted, so app pods run only on agents.

**Workload** ([k8s/app/app.yaml](k8s/app/app.yaml)).

- At least 2 replicas, requests 500m CPU / 192Mi, limits 1 CPU / 384Mi.
- Startup and liveness probes on `/healthz`, readiness on `/readyz`.
- User 10001, read-only disk, no Linux capabilities. The namespace enforces the `restricted` pod security level.
- `topologySpreadConstraints` spread new pods over both zones. Kubernetes does not move running pods: after the zone drill both pods stayed in zone A until pods were created again.
- Path: ALB, NodePort 30080, Traefik, Service, pod.
- Settings are in a ConfigMap. `platform-deploy` creates the Secret from Parameter Store at deploy time, and the pod sees it as files.

Evidence: [01-nodes.txt](evidence/cloud/01-nodes.txt), [02-pods.txt](evidence/cloud/02-pods.txt), [03-rollout.txt](evidence/cloud/03-rollout.txt).

**Rolling update and rollback.** `maxUnavailable: 0` and an 8-second `preStop` pause, so Traefik stops sending requests before a pod stops. In AWS I sent one request per second during both: the update gave 243 requests and 0 errors, the rollback 99 requests and 0 errors ([33-update-rollback.txt](evidence/cloud/33-update-rollback.txt)).

**Node / zone drill.** [drill-zone.sh](scripts/drill-zone.sh) terminated the node in zone B. The site answered all 162 requests; a new pod and a new node started in zone A ([21-zone-drill.txt](evidence/cloud/21-zone-drill.txt)).

## 5. Load balancing and auto scaling

**Load balancer.** Listener 80 redirects to 443. Listener 443 (TLS 1.2 and 1.3) forwards to port 30080 of all agents. Health check: `GET /readyz` every 10 seconds. `/metrics` is answered with 404 at the load balancer.

**Scaling for scheduled peaks.** Exhibition openings are from 18:00 to 21:00 Almaty time.

| Time | Nodes (Auto Scaling group) | Pods (HPA minimum) |
|---|---|---|
| 17:45 | minimum 2 to 3 | |
| 17:55 | | minimum 2 to 4 |
| 21:00 | | back to 2 |
| 21:10 | back to 2 | |

On 8 December the schedule ran on time: 4 pods and 3 nodes during the peak, then 2 and 2 ([28-scheduled-peak.txt](evidence/cloud/28-scheduled-peak.txt)).

The schedule prepares capacity before visitors come, because a new node needs about 3 minutes. If the peak is larger than expected, the HPA (50% CPU) adds pods up to 12 and target tracking (60% CPU) adds nodes up to 4. Three pods fill one node, so many pods really need more nodes.

**Load test.** [load/peak.js](load/peak.js): 10 requests per second, then the peak, then 10 again. k6 ran on my laptop, so about 100 ms of the latency is the distance to Frankfurt.

| Peak | Requests | Failed | p95 | Pods | Nodes |
|---|---|---|---|---|---|
| 300 per second | 220,586 | 0 | 128 ms | 2, 5, 2 | 2 |
| 600 per second | 435,919 | 303 (0.07%) | 174 ms | 2, 10, 2 | 2, 3, 4 |

At 300 the pods settled at 48% CPU, so no node was needed. At 600 the two nodes were not enough and the group added two. The 303 failures came after the peak as closed connections and timeouts. The load balancer recorded no 5xx, so I suspect my laptop's network, but I did not prove it. Evidence: [22-load-test.txt](evidence/cloud/22-load-test.txt), [23-load-test-scaling.txt](evidence/cloud/23-load-test-scaling.txt), [24-load-test-600.txt](evidence/cloud/24-load-test-600.txt), [25-load-test-600-scaling.txt](evidence/cloud/25-load-test-600-scaling.txt).

![Grafana during the load tests](evidence/cloud/screens/03-grafana-load.png)

**Self-healing.** A deleted pod was replaced in about 10 seconds with no failed request. Then I terminated a node VM without warning. 5 of 253 requests failed, all within 16 seconds, until the load balancer stopped using the node. The group started a new VM after 42 seconds, and it joined the cluster about a minute later ([31-self-healing.txt](evidence/cloud/31-self-healing.txt)).

**HTTPS.** The certificate is self-signed (ADR-5). The browser warns because no trusted authority has confirmed the owner; a real domain with a free ACM certificate fixes this.

![The site over HTTPS](evidence/cloud/screens/12-https.png)

## 6. Storage

- The bucket `ci-artur-sapashev-7260-data` has versioning, Block Public Access, SSE-S3 encryption and a policy that refuses plain HTTP. Lifecycle: attachments move to Standard-IA after 30 days, old versions and backups are deleted after 14 days. Evidence: [14-bucket.txt](evidence/cloud/14-bucket.txt).
- The app answers a download with a redirect to a signed link that is valid for 60 seconds. Test: 200 at once, 403 without the signature, 403 after 65 seconds ([19-signed-url.txt](evidence/cloud/19-signed-url.txt)).
- Each database has its own encrypted 10 GB gp3 disk, separate from the OS disk. Data Lifecycle Manager takes a snapshot every hour and keeps it for 14 days. Evidence: [13-snapshots.txt](evidence/cloud/13-snapshots.txt).

## 7. Self-hosted database

**Placement.** PostgreSQL 18: primary 10.21.21.10 in zone A, replica 10.21.22.10 in zone B, asynchronous streaming replication over TLS. Both servers run the same script; the parameter `config/db_primary_ip` decides who is the primary. Evidence: [07-replication.txt](evidence/cloud/07-replication.txt). The failover drill swapped the roles; the rebuild in section 11 put them back.

**ClickHouse.** The app writes an event for every create, update, delete and upload. The user `analytics` may only create, insert into and read the table `campus.events`. If ClickHouse is down, the site still works. Evidence: [16-clickhouse.txt](evidence/cloud/16-clickhouse.txt).

**Roles** ([postgres_init.sql](app/sql/postgres_init.sql)).

| Role | May | Denied |
|---|---|---|
| admin | owns the schema; the app never uses it | |
| app_rw | read and write rows in `items` | `drop table items`: must be owner of table items |
| app_ro | read `items`, also on the replica | `delete from items`: permission denied for table items |

Evidence: [08-roles-denied.txt](evidence/cloud/08-roles-denied.txt).

**Password policy.** `passwordcheck.min_password_length = 12`; the module also requires letters and non-letters. `alter role app_ro password 'Short1'` gives `ERROR: password is too short`. The app checker requires 12 characters with an upper-case letter, a lower-case letter and a digit; a symbol is optional. Limit: PostgreSQL cannot check a password that the client has already hashed. Evidence: [09-weak-password-db.txt](evidence/cloud/09-weak-password-db.txt), [10-weak-password-app.txt](evidence/cloud/10-weak-password-app.txt).

**Backups and RPO.**

| Failure | Recovery | Possible loss |
|---|---|---|
| Primary server or zone A | promote the replica | seconds |
| Wrong `DELETE`, corrupted data | restore `pg_dump` from S3 | up to about 11 minutes, RPO is 15 |
| Both servers | new servers + `pg_dump`, or an hourly disk snapshot | about 11 minutes, or up to 1 hour |

**Restore test.** `pg-restore-test` downloads the newest dump, restores it into a new database, compares row counts and prints the time. In AWS: 5 of 5 rows, 2 seconds ([11-restore-test.txt](evidence/cloud/11-restore-test.txt)).

**Failover drill.** [drill-db-failover.sh](scripts/drill-db-failover.sh) stops the primary VM, records the new primary, promotes the replica and measures. In AWS it took **31 seconds**, with 6 rows before and 6 after ([29-db-failover.txt](evidence/cloud/29-db-failover.txt)). The site returned errors for about 22 seconds. The old VM must be off before the replica accepts writes, so there are never two primaries. When the old server came back, its guard refused to start PostgreSQL as a second primary, and `pg-rejoin` rebuilt it as a replica ([30-db-rejoin.txt](evidence/cloud/30-db-rejoin.txt)). The 31 seconds do not include the time a person needs to notice the alarm and start the script.

**Self-hosted or RDS?**

| | Self-hosted (this project) | RDS Multi-AZ |
|---|---|---|
| Backups | my scripts, my restore tests | automatic, restore to any second |
| Patching | me, replica first | maintenance window |
| Failover | a script started by a person | automatic, usually 1 to 2 minutes |
| Monitoring | my metrics script and alarms | built in |
| Cost | two t4g.micro and disks, about $16 a month | roughly twice as much for a small Multi-AZ instance |
| Effort | high: about 100 lines of scripts and drills | low |
| Control | any extension, any setting | only what AWS allows |

I would choose RDS for almost any real product: an engineer's hour costs more than the price difference. Self-hosting makes sense for an extension RDS does not support, for very large databases, or for learning.

## 8. Identity and secrets

One role per kind of server ([modules/security](terraform/modules/security/main.tf)):

| Role | Parameters | S3 | Other |
|---|---|---|---|
| k3s-server | app secrets, agent token, Grafana password | read `deploy/` | describe instances |
| k3s-agent (also used by app pods) | agent token | read and write `items/` | pull its own image |
| postgres | database passwords, primary address | read and write `backups/` | publish metrics |
| clickhouse | its own password | none | publish metrics |
| GitHub CI | none | write `deploy/` | push its own image, run one SSM document on one server |

I did not use the AWS policy `AmazonSSMManagedInstanceCore`, because it allows `ssm:GetParameter` on everything: every server could read every secret.

**Path of a secret.** Terraform generates it as an *ephemeral* value and sends it to Parameter Store through a *write-only* argument, so it is not in the state. A server reads it with its role. Pods get files that only root and the app's group can read (mode 0440; Kubernetes adds group access for a non-root pod). Evidence: [04-secret-files.txt](evidence/cloud/04-secret-files.txt).

**No secrets elsewhere.** gitleaks checks the whole history in CI, startup scripts contain only names and addresses, and there are no secret outputs. One exception: the private key of the self-signed certificate is in the state, which is in an encrypted private bucket.

**Known risk.** App pods share the node's role, so a hacked pod could read the agent token. On EKS I would give pods their own roles.

**Rotation of the `app_rw` password without downtime (plan).**

1. As admin, create a second login `app_rw_b` with the same grants and a new password.
2. Put the new user and password into `DB_URL` and Parameter Store, then deploy. The rolling update moves pods one by one while both logins work.
3. When no session uses `app_rw` (`pg_stat_activity`), disable it. Next time, switch back the same way.

## 9. Containers and CI/CD

- **Image.** Multi-stage build, user 10001, health check. The ECR tag is the git SHA and cannot be overwritten. Trivy: no fixable HIGH or CRITICAL findings on 8 December 2026.
- **Pipeline** ([ci.yml](.github/workflows/ci.yml)): lint, tests and shellcheck; gitleaks and Trivy config; Terraform fmt and validate; image build and scan; push; deploy. Green run with a deployment: [e164dc3](https://github.com/Arito1/css4005-final-project/actions/runs/48150162382). In [pull request 1](https://github.com/Arito1/css4005-final-project/pull/1) I changed the minimum password length from 12 to 8, against my variant. The job `test` failed, so `image` and `deploy` did not run. I closed it without merging.

  ![Run blocked by a test](evidence/cloud/screens/11-blocked-by-test.png)

- **Deploy.** CI uploads the manifests to S3 and starts the SSM document `ci-artur-sapashev-7260-deploy`. The server applies them and waits for the readiness probes. If they do not pass, it goes back to the previous version and the job fails ([rehearsal](evidence/local/k8s-broken-deploy.txt)).
- **Rollback.** Run the workflow with action `rollback` ([run](https://github.com/Arito1/css4005-final-project/actions/runs/48151185231)). It skips the build and returns to the previous version in 36 seconds.

  ![Rollback run](evidence/cloud/screens/10-rollback.png)

- **Sign-in to AWS.** GitHub OIDC: the job gets a role for one hour, only from the `main` branch of this repository. There are no AWS keys in GitHub to steal.

## 10. Security checks: findings

| Check | Tool | Finding | Severity | Status |
|---|---|---|---|---|
| Secret scan | gitleaks | none | | clean |
| Image scan | Trivy | no fixable HIGH or CRITICAL | | clean |
| IaC scan | Trivy config | Grafana had a writable disk (KSV-0014) | HIGH | fixed |
| | | load balancer is public (AWS-0053) | HIGH | accepted: it is the entry point |
| | | outbound 443 to any address (AWS-0104) | CRITICAL | accepted: packages and AWS APIs; interface endpoints do not fit the budget |
| | | buckets without a customer KMS key (AWS-0132) | HIGH | accepted: SSE-S3 is on, a key costs $1 per month |
| | | SNS topic not encrypted (AWS-0095) | HIGH | accepted: alarms cannot use the free AWS key, messages hold no secrets |
| | | instance without IMDSv2 / encrypted disk (AWS-0028, AWS-0131) | HIGH | false positive: both are set in the launch template |
| | | secrets in a ConfigMap (KSV-0109) | HIGH | false positive: file paths, not values |
| | | Fluent Bit runs as root (KSV-0118) | HIGH | accepted: needed to read node logs, other capabilities dropped |
| Password policy | PostgreSQL, app, pytest | weak passwords rejected in all three | | enforced |
| Network review | manual | only the ALB accepts traffic from 0.0.0.0/0 | | OK |
| Storage review | manual | no public bucket, all disks encrypted | | OK |
| IAM review | manual | managed SSM policy could read all secrets | HIGH | fixed: own policy |
| TLS | manual | self-signed certificate | MEDIUM | accepted: no domain |
| TLS | manual | app to ClickHouse is plain HTTP inside the VPC | LOW | accepted: events hold no personal data |

Accepted findings with reasons are also in [.trivyignore.yaml](.trivyignore.yaml).

## 11. Infrastructure as Code

```
terraform/bootstrap          state bucket, ECR, CI role, budget (run once)
terraform/platform           connects the modules, holds the variant
terraform/modules/network    VPC, subnets, NAT, security groups, NACL
terraform/modules/security   secrets, IAM roles
terraform/modules/storage    bucket
terraform/modules/database   PostgreSQL, ClickHouse, disks, snapshots
terraform/modules/cluster    k3s server, agents, scaling, ALB, deploy document
terraform/modules/monitoring logs, alarms, dashboard
```

The state is in a private, encrypted, versioned S3 bucket with a lock file. CI runs `fmt -check` and `validate`.

**Rebuild from zero, 9 December 2026** ([34-rebuild.txt](evidence/cloud/34-rebuild.txt)):

| Step | Time |
|---|---|
| `terraform destroy`, 129 resources | 4 min 12 s |
| `terraform apply`, 129 resources | 4 min 52 s |
| From the start of `apply` to a working site, including the app deployment | 5 min 25 s |

The rebuild starts with an empty database, because `destroy` also deletes the backups. [seed.sh](scripts/seed.sh) added the five exhibitions again.

![The site after the rebuild](evidence/cloud/screens/14-rebuilt-site.png)

The plan after the rebuild showed a bug: Terraform wanted to remove `user_data` from four servers, because they get it from a launch template. The next `apply` would have restarted both databases. I added `user_data` to `ignore_changes`, and the plan now says "No changes".

## 12. Monitoring and logging

- **Grafana** (in the cluster): requests, errors, duration, HPA replicas, pods per node, node CPU and memory, restarts. Screenshots: section 5 and [nodes](evidence/cloud/screens/04-grafana-nodes.png).
- **CloudWatch dashboard:** ALB requests, 5xx and latency; node CPU and count; replication lag, connections and disk ([database part](evidence/cloud/screens/06-cloudwatch-database.png)).

![CloudWatch dashboard](evidence/cloud/screens/05-cloudwatch-dashboard.png)

| Alarm | Fires when |
|---|---|
| node-cpu | agent CPU above 70% for 2 minutes |
| 5xx | more than 10 answers with 5xx in a minute |
| unhealthy-nodes | a node fails `/readyz` for 2 minutes |
| p95-latency | p95 above 1 second for 3 minutes |
| replication-lag | replica more than 60 seconds behind, or disconnected, for 5 minutes |
| db-disk-a, db-disk-b | data disk above 80% |

**Alarm test.** I stopped the replica. `replication-lag` sent an e-mail, but only after 10 minutes instead of 5 ([32-replication-alarm.txt](evidence/cloud/32-replication-alarm.txt)). The metric was simply missing, and CloudWatch waits longer for missing data. Now the script sends 9999 when no replica is connected. When the replica came back, the alarm returned to OK. The second e-mail is [here](evidence/cloud/screens/09-ok-email.png).

![E-mail of the alarm](evidence/cloud/screens/08-alarm-email.png)

**Logs.** Fluent Bit sends pod logs and the CloudWatch agent sends database logs to CloudWatch Logs, kept for 7 days. The saved query `follow-request-id` finds one request first in Traefik and then in the app. Evidence: [20-request-id.txt](evidence/cloud/20-request-id.txt).

## 13. High availability, Well-Architected and cost

**Zone failure.** The drill took out zone B of the app tier: 162 requests, 0 errors (section 4). If zone A fails, the site keeps answering after a database failover, but pods cannot be rescheduled until the k3s server is back (ADR-4).

**Well-Architected review.**

- **Operational excellence.** Everything is code, deployment is one workflow, and drills are scripts. A rehearsal in Docker found two bugs before AWS cost anything (one is in section 14).
- **Security.** One public entry point, no SSH, one role per server type, no stored AWS keys, secrets outside git and state, scans in CI.
- **Reliability.** Two zones, self-healing pods and nodes, a database replica, backups every 10 minutes with a restore test. Weak points: one k3s server, one NAT, manual failover.
- **Performance efficiency.** Capacity is ready before the known peak, and HPA and target tracking cover surprises. Files are downloaded from S3, not through the app.
- **Cost optimization.** ARM servers, one NAT, a free S3 endpoint, Parameter Store, short log retention, and the platform is deleted when not needed.
- **Sustainability.** Graviton uses less energy for the same work, extra nodes exist for about three hours a day, old data is deleted automatically.

**Cost.** My estimate for eu-central-1. I checked the prices of servers, NAT, load balancer, addresses and disks in the AWS Price List API on 9 December.

| Part | USD per hour |
|---|---|
| 4 × t4g.small (k3s server, 2 agents, ClickHouse) | 0.077 |
| 2 × t4g.micro (PostgreSQL) | 0.019 |
| NAT gateway | 0.052 |
| ALB with 1 LCU | 0.035 |
| 3 public IPv4 addresses | 0.015 |
| 90 GB gp3 disks, metrics, alarms | 0.022 |
| **Total** | **about 0.22, or $160 for a full month** |

A full month is far above the $15 cap, so the platform runs only for building, testing and the demo: $15 is about 68 hours. 

**Estimate and actual.** The first build ran for about 12.5 hours, which is about $2.75 by my estimate, plus extra nodes during the tests. On 9 December Cost Explorer showed only $0.31 for the whole account (before credits), because AWS billing data arrives with a delay of up to a day or more. Credits pay for all of it.

![Budget](evidence/cloud/screens/13-budget.png)

Optimizations: (1) delete the platform when it is not used, the largest saving; (2) ARM instead of x86, about 20% less for servers; (3) one NAT and a free S3 endpoint; (4) Parameter Store instead of Secrets Manager, $3.20 per month less; (5) extra nodes only during the peak.

**Teardown.** [teardown.sh](scripts/teardown.sh) also deletes snapshots, which Terraform does not know about. On 9 December I deleted the whole platform: 129 resources and 36 snapshots. After that no servers, disks, snapshots, networks, NAT gateways, addresses or load balancers were left, only the Terraform state bucket and the other parts of `bootstrap` ([34-rebuild.txt](evidence/cloud/34-rebuild.txt)). Then I built it again for the timing above. After grading I delete it for good, together with `bootstrap`.

## 14. Reflection

- **Hardest problem.** The app could not start, but the database looked healthy. The database was created without UTF-8, so the app got bytes instead of text. Setting UTF-8 fixed it.
- **What surprised me.** When I tested the replication alarm, it came after 10 minutes, not 5. The server sent no data, and CloudWatch waited longer. Now the server sends 9999 when replication is broken.
- **What I would improve.** Three k3s servers instead of one, automatic database failover and a real domain with a trusted certificate.
- **What I did myself.** I set up the AWS account and the GitHub repository with its variables, and pushed the code. I ran the network test from CloudShell, the rollback and the blocked pull request in GitHub, checked the alarm e-mails and the budget, and recorded the demo video.
- **AI and sources.** Claude Code wrote the infrastructure code, the scripts and the text of this report, including this section, from my variant. It also ran the deployment and most of the drills with my approval. Other sources: course template `weeebdev-edu/css4005-final-project`; documentation of AWS, k3s, PostgreSQL, Terraform and Traefik.
