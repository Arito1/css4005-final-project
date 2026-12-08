# Architecture Decision Records

## ADR-1. One NAT gateway for both zones

- **Context.** Private servers need outbound internet for packages, images and AWS APIs. A NAT gateway costs about $0.05 per hour plus traffic, and my budget is $15 per month.
- **Decision.** One NAT gateway in zone A. S3 traffic uses a free gateway endpoint and does not pass through it.
- **Alternatives.** Two NAT gateways (zone-independent, twice the price). A NAT instance (cheaper, but one more server to patch). Interface endpoints (about $0.01 per hour each per zone, and I would need at least six).
- **Consequences.** If zone A fails, zone B keeps serving visitors, because incoming traffic does not use NAT. New nodes cannot start in zone B until NAT is back.

## ADR-2. SSM Parameter Store instead of Secrets Manager

- **Context.** The platform has eight secrets.
- **Decision.** `SecureString` standard parameters: encrypted with KMS, no extra charge. Terraform writes them with write-only arguments, so the values are not in the state file.
- **Alternatives.** Secrets Manager: built-in rotation, but $0.40 per secret = $3.20 per month, a fifth of my budget.
- **Consequences.** I rotate secrets by my own procedure (REPORT.md, section 8).

## ADR-3. Asynchronous replication, manual failover, a guard against two primaries

- **Context.** RPO is 15 minutes and RTO is 1 hour. There are two PostgreSQL servers.
- **Decision.** Asynchronous streaming replication. A person starts the failover script. The app has both addresses in `DB_URL` with `target_session_attrs=read-write`, so it finds the new primary by itself. The parameter `config/db_primary_ip` says who the primary is, and `pg-guard` does not let any other server start as a primary.
- **Alternatives.** Synchronous replication: no data loss, but every write waits for the other zone, and with only two servers a dead replica blocks writes. Patroni: automatic failover, but it needs a three-node consensus store.
- **Consequences.** A failover may lose the last moments of writes, far less than 15 minutes. The guard fails closed: if Parameter Store cannot be reached, a restarting primary waits. I prefer a short outage to two databases with different data.

## ADR-4. ALB to Traefik on NodePort; the node group uses EC2 health checks

- **Context.** My variant is `k3s-on-autoscaled-vms`. The load balancer must reach pods on nodes that come and go.
- **Decision.** Traefik runs on every agent (DaemonSet) behind NodePort 30080, and the Auto Scaling group registers its nodes in the target group. The ALB checks `/readyz`. The group itself uses `EC2` health checks.
- **Alternatives.** AWS Load Balancer Controller: sends traffic straight to pods, but needs more IAM rights and another component. `ELB` health checks on the group: dangerous here, because `/readyz` is red when the database is down, and the group would then destroy healthy nodes again and again.
- **Consequences.** The group does not replace a node whose operating system works but whose k3s is broken. The ALB stops using such a node and the `unhealthy-nodes` alarm tells me.
- **Known limit.** There is one k3s server. If it is down, running pods keep serving, but nothing is rescheduled until it returns. Three servers would remove this limit and cost more.

## ADR-5. Self-signed certificate on the load balancer

- **Context.** HTTPS is required and I have no domain.
- **Decision.** Terraform creates a self-signed certificate and imports it into ACM. HTTP redirects to HTTPS.
- **Alternatives.** A domain with a free ACM certificate: the right choice for production, about $10 per year.
- **Consequences.** Traffic is encrypted, but browsers show a warning because no trusted authority confirms who the server is. The private key is in the Terraform state, which is in an encrypted private bucket.

## ADR-6. ARM servers, and the platform exists only while I need it

- **Context.** Running all the time would cost about ten times my budget.
- **Decision.** Graviton (`t4g`) servers, about 20% cheaper than `t3`. Build, collect evidence, `terraform destroy`. Images, the CI role and the budget alert are in a separate Terraform root (`bootstrap`) and stay.
- **Alternatives.** Everything on one VM: cheap, but no zones, no failover and nothing to demonstrate.
- **Consequences.** The image is built on ARM runners in GitHub Actions. Every rebuild proves that the code is complete.
