variable "prefix" { type = string }
variable "region" { type = string }
variable "vpc_id" { type = string }
variable "public_subnet_ids" { type = list(string) }
variable "app_subnet_ids" { type = list(string) }
variable "security_group_ids" { type = map(string) }
variable "instance_profiles" { type = map(string) }
variable "ami_id" { type = string }
variable "instance_type" { type = string }
variable "server_ip" { type = string }
variable "db_ips" { type = map(string) }
variable "bucket" { type = string }
variable "ecr_repository_url" { type = string }
variable "k3s_version" { type = string }
variable "node_cpu_target" { type = number }
variable "repo_root" { type = string }

variable "agents" {
  type = object({ min = number, peak = number, max = number })
}

variable "peak" {
  type = object({ time_zone = string, nodes_up = string, nodes_down = string })
}
