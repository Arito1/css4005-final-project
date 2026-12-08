output "vpc_id" {
  value = aws_vpc.this.id
}

# { public = [id_a, id_b], app = [...], db = [...] }
output "subnet_ids" {
  value = { for tier in keys(local.tiers) : tier => [for i in [0, 1] : aws_subnet.this["${tier}-${i}"].id] }
  # Instances need working internet (NAT) at first boot, so wait for the routes.
  depends_on = [aws_route_table_association.this, aws_network_acl_rule.db, aws_vpc_endpoint.s3]
}

output "cidrs" {
  value = local.cidrs
}

output "security_group_ids" {
  value      = { for name, sg in aws_security_group.this : name => sg.id }
  depends_on = [aws_vpc_security_group_egress_rule.https, aws_vpc_security_group_egress_rule.internal, aws_vpc_security_group_ingress_rule.this]
}
