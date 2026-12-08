# VPC 10.21.0.0/16, 3 tiers x 2 zones, one NAT gateway, chained security groups, DB NACL.
locals {
  # third octet of each /24:   zone a  zone b
  tiers = {
    public = [1, 2]
    app    = [11, 12]
    db     = [21, 22]
  }
  subnets = merge([
    for tier, octets in local.tiers : {
      for i, octet in octets : "${tier}-${i}" => {
        tier = tier
        zone = var.zones[i]
        cidr = cidrsubnet(var.vpc_cidr, 8, octet)
      }
    }
  ]...)
  cidrs = { for tier, octets in local.tiers : tier => [for o in octets : cidrsubnet(var.vpc_cidr, 8, o)] }
}

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_hostnames = true
  tags                 = { Name = "${var.prefix}-vpc" }
}

# The VPC's default security group stays empty, so nothing can use it by accident.
resource "aws_default_security_group" "empty" {
  vpc_id = aws_vpc.this.id
}

resource "aws_subnet" "this" {
  for_each          = local.subnets
  vpc_id            = aws_vpc.this.id
  availability_zone = each.value.zone
  cidr_block        = each.value.cidr
  tags              = { Name = "${var.prefix}-${each.value.tier}-${each.value.zone}" }
}

# ---------- Routing ----------
resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = "${var.prefix}-igw" }
}

resource "aws_eip" "nat" {
  domain = "vpc"
  tags   = { Name = "${var.prefix}-nat" }
}

# One NAT for both zones: see docs/ADR.md, ADR-1.
resource "aws_nat_gateway" "this" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.this["public-0"].id
  tags          = { Name = "${var.prefix}-nat" }
  depends_on    = [aws_internet_gateway.this]
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }
  tags = { Name = "${var.prefix}-public" }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.this.id
  }
  tags = { Name = "${var.prefix}-private" }
}

resource "aws_route_table_association" "this" {
  for_each       = local.subnets
  subnet_id      = aws_subnet.this[each.key].id
  route_table_id = each.value.tier == "public" ? aws_route_table.public.id : aws_route_table.private.id
}

# Free. S3 traffic (attachments, backups, image layers, dnf) skips the paid NAT.
resource "aws_vpc_endpoint" "s3" {
  vpc_id          = aws_vpc.this.id
  service_name    = "com.amazonaws.${var.region}.s3"
  route_table_ids = [aws_route_table.private.id]
  tags            = { Name = "${var.prefix}-s3" }
}

# ---------- Security groups: internet -> alb -> k3s -> postgres / clickhouse ----------
resource "aws_security_group" "this" {
  for_each = {
    alb        = "Load balancer, the only thing open to the internet"
    k3s        = "Kubernetes server and agents"
    postgres   = "PostgreSQL primary and replica"
    clickhouse = "ClickHouse analytics"
  }
  name        = "${var.prefix}-${each.key}"
  description = each.value
  vpc_id      = aws_vpc.this.id
  tags        = { Name = "${var.prefix}-${each.key}" }
}

locals {
  # to = who receives the traffic; from = a security group name or "internet"
  ingress = {
    alb_http         = { to = "alb", from = "internet", port = 80, proto = "tcp", why = "HTTP, redirected to HTTPS" }
    alb_https        = { to = "alb", from = "internet", port = 443, proto = "tcp", why = "HTTPS" }
    k3s_ingress      = { to = "k3s", from = "alb", port = 30080, proto = "tcp", why = "ALB to Traefik NodePort" }
    k3s_api          = { to = "k3s", from = "k3s", port = 6443, proto = "tcp", why = "Kubernetes API" }
    k3s_vxlan        = { to = "k3s", from = "k3s", port = 8472, proto = "udp", why = "Pod network between nodes" }
    k3s_kubelet      = { to = "k3s", from = "k3s", port = 10250, proto = "tcp", why = "kubelet metrics and logs" }
    postgres_app     = { to = "postgres", from = "k3s", port = 5432, proto = "tcp", why = "App pods to the database" }
    postgres_replica = { to = "postgres", from = "postgres", port = 5432, proto = "tcp", why = "Streaming replication" }
    clickhouse_app   = { to = "clickhouse", from = "k3s", port = 8123, proto = "tcp", why = "App pods to analytics" }
  }
}

resource "aws_vpc_security_group_ingress_rule" "this" {
  for_each                     = local.ingress
  security_group_id            = aws_security_group.this[each.value.to].id
  referenced_security_group_id = each.value.from == "internet" ? null : aws_security_group.this[each.value.from].id
  cidr_ipv4                    = each.value.from == "internet" ? "0.0.0.0/0" : null
  ip_protocol                  = each.value.proto
  from_port                    = each.value.port
  to_port                      = each.value.port
  description                  = each.value.why
}

# Outbound mirrors the internal inbound rules...
resource "aws_vpc_security_group_egress_rule" "internal" {
  for_each                     = { for name, rule in local.ingress : name => rule if rule.from != "internet" }
  security_group_id            = aws_security_group.this[each.value.from].id
  referenced_security_group_id = aws_security_group.this[each.value.to].id
  ip_protocol                  = each.value.proto
  from_port                    = each.value.port
  to_port                      = each.value.port
  description                  = each.value.why
}

# ...plus HTTPS out for packages, images and AWS APIs (SSM, ECR, CloudWatch).
resource "aws_vpc_security_group_egress_rule" "https" {
  for_each          = toset(["k3s", "postgres", "clickhouse"])
  security_group_id = aws_security_group.this[each.key].id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  description       = "Packages, images, AWS APIs"
}

# ---------- Second layer: stateless NACL on the DB subnets ----------
# Even if somebody opens a security group by mistake, the public tier still cannot get in.
locals {
  nacl_rules = concat(
    [for i, c in local.cidrs.public : { n = 90 + i, egress = false, action = "deny", proto = "-1", cidr = c, from = 0, to = 0 }],
    [for i, c in local.cidrs.app : { n = 100 + i, egress = false, action = "allow", proto = "tcp", cidr = c, from = 5432, to = 5432 }],
    [for i, c in local.cidrs.app : { n = 110 + i, egress = false, action = "allow", proto = "tcp", cidr = c, from = 8123, to = 8123 }],
    [for i, c in local.cidrs.db : { n = 120 + i, egress = false, action = "allow", proto = "tcp", cidr = c, from = 5432, to = 5432 }],
    # replies to the replication connection
    [for i, c in local.cidrs.db : { n = 130 + i, egress = false, action = "allow", proto = "tcp", cidr = c, from = 32768, to = 60999 }],
    [
      { n = 190, egress = false, action = "deny", proto = "-1", cidr = var.vpc_cidr, from = 0, to = 0 },
      # replies to our own outbound HTTPS; 5432 and 8123 are outside this range
      { n = 200, egress = false, action = "allow", proto = "tcp", cidr = "0.0.0.0/0", from = 32768, to = 60999 },
      { n = 100, egress = true, action = "allow", proto = "tcp", cidr = "0.0.0.0/0", from = 443, to = 443 },
      # replication out, and replies to clients inside the VPC
      { n = 110, egress = true, action = "allow", proto = "tcp", cidr = var.vpc_cidr, from = 1024, to = 65535 },
    ],
  )
}

resource "aws_network_acl" "db" {
  vpc_id     = aws_vpc.this.id
  subnet_ids = [for k, s in local.subnets : aws_subnet.this[k].id if s.tier == "db"]
  tags       = { Name = "${var.prefix}-db" }
}

resource "aws_network_acl_rule" "db" {
  for_each       = { for r in local.nacl_rules : "${r.egress ? "out" : "in"}-${r.n}" => r }
  network_acl_id = aws_network_acl.db.id
  rule_number    = each.value.n
  egress         = each.value.egress
  rule_action    = each.value.action
  protocol       = each.value.proto
  cidr_block     = each.value.cidr
  from_port      = each.value.from
  to_port        = each.value.to
}
