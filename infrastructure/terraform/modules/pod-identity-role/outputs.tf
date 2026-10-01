output "role_arn" {
  description = "ARN of the IAM role bound to the ServiceAccount via Pod Identity."
  value       = aws_iam_role.this.arn
}

output "role_name" {
  description = "Name of the IAM role."
  value       = aws_iam_role.this.name
}
