# One region, one project, one host. The values that several files share
# live here so that each name is written exactly once.

provider "aws" {
  region = local.region

  # Every resource that supports tags gets this one. Instances, their volumes
  # and the Auto Scaling group are tagged explicitly in compute.tf because
  # provider default tags do not reach what a launch template creates.
  default_tags {
    tags = {
      Project = local.project
    }
  }
}

data "aws_caller_identity" "current" {}

data "aws_partition" "current" {}

locals {
  project = "theclamlife"
  region  = "us-east-1"

  # Fixed names. The instance policy and the first-boot script both need the
  # group's name, and taking it from the group resource would be a cycle:
  # group -> launch template -> instance profile -> policy -> group.
  group_name     = "theclamlife-web"
  lifecycle_hook = "theclamlife-web-ready"

  # The site workflows find the host by these two tags, and their roles may
  # send commands only to instances that carry both.
  instance_tags = {
    Name    = "theclamlife-web"
    Project = local.project
    Role    = "web"
  }

  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  ec2_arn    = "arn:${local.partition}:ec2:${local.region}:${local.account_id}"
  ssm_arn    = "arn:${local.partition}:ssm:${local.region}:${local.account_id}"
}
