output "ecr_repository_url" {
  description = "Set as GitHub variable ECR_REPOSITORY (the name part) / used by the app stack."
  value       = aws_ecr_repository.app.repository_url
}

output "ecr_repository_name" {
  value = aws_ecr_repository.app.name
}

output "github_actions_role_arn" {
  description = "Set as GitHub variable AWS_ROLE_ARN."
  value       = aws_iam_role.github_actions.arn
}
