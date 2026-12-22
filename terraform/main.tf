# One region, one project, one host. The values that several files share
# live here so that each name is written exactly once.
#
# "theclamlife" is the name of the project and of everything it owns in the
# account. It is also the first of the sites the host serves; the list of
# sites is sites.yml, one directory up.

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

  # The sites this host serves. Ansible and the scripts on the host read the
  # same file, so a site is added in one place.
  sites = {
    for key, site in yamldecode(file("${path.module}/../sites.yml")).sites :
    key => { domain = site.domain }
  }

  # Every site has two channels. The key is "<site>/<channel>", which is also
  # the end of the channel parameter's name.
  channels = {
    for pair in setproduct(keys(local.sites), ["preview", "live"]) :
    "${pair[0]}/${pair[1]}" => { site = pair[0], channel = pair[1] }
  }

  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  ec2_arn    = "arn:${local.partition}:ec2:${local.region}:${local.account_id}"
  ssm_arn    = "arn:${local.partition}:ssm:${local.region}:${local.account_id}"
}
