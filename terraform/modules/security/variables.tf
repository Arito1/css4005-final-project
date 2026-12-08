variable "prefix" { type = string }
variable "region" { type = string }
variable "bucket_arn" { type = string }
variable "ecr_repository_arn" { type = string }
variable "initial_db_primary_ip" { type = string }
variable "password_min_length" { type = number }
variable "password_require_symbol" { type = bool }
variable "secrets_version" { type = number }

variable "secret_length" {
  type    = number
  default = 40
}
