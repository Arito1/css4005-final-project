output "instance_profiles" {
  value      = { for k, p in aws_iam_instance_profile.this : k => p.name }
  depends_on = [aws_iam_role_policy.this, aws_ssm_parameter.secret, aws_ssm_parameter.db_primary_ip]
}
