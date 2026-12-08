data "aws_availability_zones" "available" {
  state = "available"
}

# Latest Amazon Linux 2023 for ARM (Graviton)
data "aws_ssm_parameter" "ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
}

# Created by terraform/bootstrap, so images survive "terraform destroy" of the platform
data "aws_ecr_repository" "app" {
  name = "${var.resource_prefix}-app"
}

locals {
  prefix    = var.resource_prefix
  repo_root = "${path.root}/../.."
  zones     = slice(data.aws_availability_zones.available.names, 0, 2)
  ami_id    = nonsensitive(data.aws_ssm_parameter.ami.value)

  # Fixed private addresses, so servers find each other without paid DNS
  server_ip = cidrhost(var.vpc_cidr, 11 * 256 + 10) # 10.21.11.10
  db_ips = {
    postgres-a = cidrhost(var.vpc_cidr, 21 * 256 + 10) # 10.21.21.10
    postgres-b = cidrhost(var.vpc_cidr, 22 * 256 + 10) # 10.21.22.10
    clickhouse = cidrhost(var.vpc_cidr, 21 * 256 + 20) # 10.21.21.20
  }
}

module "network" {
  source   = "../modules/network"
  prefix   = local.prefix
  region   = var.region
  vpc_cidr = var.vpc_cidr
  zones    = local.zones
}

module "storage" {
  source                = "../modules/storage"
  prefix                = local.prefix
  backup_retention_days = var.backup_retention_days
}

module "security" {
  source                  = "../modules/security"
  prefix                  = local.prefix
  region                  = var.region
  bucket_arn              = module.storage.bucket_arn
  ecr_repository_arn      = data.aws_ecr_repository.app.arn
  initial_db_primary_ip   = local.db_ips["postgres-a"]
  password_min_length     = var.password_min_length
  password_require_symbol = var.password_require_symbol
  secrets_version         = var.secrets_version
}

module "database" {
  source                = "../modules/database"
  prefix                = local.prefix
  region                = var.region
  zones                 = local.zones
  vpc_cidr              = var.vpc_cidr
  cidrs                 = module.network.cidrs
  subnet_ids            = module.network.subnet_ids.db
  security_group_ids    = module.network.security_group_ids
  instance_profiles     = module.security.instance_profiles
  private_ips           = local.db_ips
  ami_id                = local.ami_id
  bucket                = module.storage.bucket
  password_min_length   = var.password_min_length
  backup_retention_days = var.backup_retention_days
  repo_root             = local.repo_root
}

module "cluster" {
  source             = "../modules/cluster"
  prefix             = local.prefix
  region             = var.region
  vpc_id             = module.network.vpc_id
  public_subnet_ids  = module.network.subnet_ids.public
  app_subnet_ids     = module.network.subnet_ids.app
  security_group_ids = module.network.security_group_ids
  instance_profiles  = module.security.instance_profiles
  ami_id             = local.ami_id
  instance_type      = "t4g.small"
  server_ip          = local.server_ip
  db_ips             = local.db_ips
  bucket             = module.storage.bucket
  ecr_repository_url = data.aws_ecr_repository.app.repository_url
  k3s_version        = var.k3s_version
  agents             = var.agents
  peak               = var.peak
  node_cpu_target    = var.alert_cpu_pct - 10 # add a node before the alarm fires
  repo_root          = local.repo_root
}

module "monitoring" {
  source                  = "../modules/monitoring"
  prefix                  = local.prefix
  region                  = var.region
  alert_email             = var.alert_email
  alert_cpu_pct           = var.alert_cpu_pct
  alert_5xx_per_min       = var.alert_5xx_per_min
  alb_arn_suffix          = module.cluster.alb_arn_suffix
  target_group_arn_suffix = module.cluster.target_group_arn_suffix
  agents_asg_name         = module.cluster.agents_asg_name
  db_ips                  = local.db_ips
}

output "url" {
  value = "https://${module.cluster.alb_dns_name}"
}

output "bucket" {
  value = module.storage.bucket
}

output "server_instance_id" {
  value = module.cluster.server_instance_id
}

output "db_instance_ids" {
  value = module.database.instance_ids
}

output "agents_asg_name" {
  value = module.cluster.agents_asg_name
}
