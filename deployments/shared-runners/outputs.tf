output "webhook_endpoint" {
  description = "API Gateway webhook URL — configure this in your GitHub App settings"
  value       = module.runners.webhook.endpoint
}

output "webhook_secret" {
  description = "Webhook secret — configure this in your GitHub App settings"
  value       = random_id.webhook_secret.hex
  sensitive   = true
}

output "webhook_authorizer" {
  description = "Inputs for scripts/webhook-authorizer.sh verify (or detach, to roll back)"
  value = {
    api_id        = module.runners.webhook.gateway.id
    authorizer_id = aws_apigatewayv2_authorizer.webhook.id
    function_name = aws_lambda_function.webhook_authorizer.function_name
    log_group     = aws_cloudwatch_log_group.webhook_authorizer.name
    route_key     = local.webhook_route_key
  }
}

output "runners_label_arm64" {
  description = "GitHub Actions label set for arm64 self-hosted jobs"
  value       = "[\"self-hosted\", \"linux\", \"arm64\"]"
}

output "runners_label_amd64" {
  description = "GitHub Actions label set for amd64 self-hosted jobs"
  value       = "[\"self-hosted\", \"linux\", \"x64\"]"
}

output "runners_label_windows" {
  description = "GitHub Actions label set for Windows x64 self-hosted jobs"
  value       = "[\"self-hosted\", \"windows\", \"x64\"]"
}

output "runners_label_windows_release" {
  description = "GitHub Actions label set for Windows x64 release builds on ephemeral runners"
  value       = "[\"self-hosted\", \"windows-x64-release\"]"
}

output "ami_release_configuration" {
  description = "Values to configure as GitHub Actions repository secrets after apply"
  value = {
    build_role_arn                  = aws_iam_role.ami_build.arn
    promotion_role_arns             = { for architecture, role in aws_iam_role.ami_promotion : architecture => role.arn }
    builder_instance_profile_name   = aws_iam_instance_profile.ami_builder.name
    validator_instance_profile_name = aws_iam_instance_profile.ami_validator.name
    builder_security_group_id       = aws_security_group.ami_builder.id
    validator_security_group_id     = aws_security_group.ami_validator.id
    subnet_id                       = var.subnet_ids[0]
    active_parameter_arns           = { for architecture, parameter in aws_ssm_parameter.runner_ami_active : architecture => parameter.arn }
    previous_parameter_arns         = { for architecture, parameter in aws_ssm_parameter.runner_ami_previous : architecture => parameter.arn }
    recovery_parameter_arns         = { for architecture, parameter in aws_ssm_parameter.runner_ami_recovery : architecture => parameter.arn }
  }
}
