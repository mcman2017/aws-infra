output "elastic_ip" {
  description = "Public address of the origin, for the Cloudflare DNS records. Marked sensitive so it is not printed in public workflow logs; read it in the EC2 console under Elastic IPs."
  value       = aws_eip.web.public_ip
  sensitive   = true
}

output "autoscaling_group" {
  description = "Name of the Auto Scaling group that keeps the one host alive."
  value       = aws_autoscaling_group.web.name
}

output "instance_profile" {
  description = "Instance profile the host runs with."
  value       = aws_iam_instance_profile.web.name
}
