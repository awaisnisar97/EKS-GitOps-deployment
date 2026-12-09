#RDS

output "master_user_secret" {
  description = "The ARN of the secret containing the master user password"
  value       = module.rds.master_user_secret
}

output "rds_address" {
  description = "The address of the RDS instance"
  value       = module.rds.address
}

output "vpc_id" {
  description = "The VPC containing the EKS cluster"
  value       = module.vpc.vpc_id
}