output "instance_id" {
  value = aws_instance.app.id
}

output "public_ip" {
  value = var.enable_elastic_ip ? aws_eip.app[0].public_ip : aws_instance.app.public_ip
}

output "app_url" {
  value = "http://${var.enable_elastic_ip ? aws_eip.app[0].public_ip : aws_instance.app.public_ip}/"
}

output "log_group" {
  value = aws_cloudwatch_log_group.app.name
}

output "ssm_session_command" {
  description = "Shell access without SSH keys or an open port 22."
  value       = "aws ssm start-session --target ${aws_instance.app.id} --region ${var.region}"
}
