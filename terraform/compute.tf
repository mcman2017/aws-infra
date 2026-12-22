# One instance, kept alive and kept fresh by an Auto Scaling group of one.
# The instance holds nothing that is not in Git, S3 or Parameter Store, so
# replacing it is the answer to patching, to failure and to "is it still
# reproducible".

locals {
  instance_type = "t4g.small"
}

# The one stable public address. Cloudflare's DNS records point here, and
# each new instance takes the address over when it is ready to serve.
resource "aws_eip" "web" {
  domain = "vpc"

  tags = {
    Name = "theclamlife-web"
  }

  depends_on = [aws_internet_gateway.main]
}

# The instance needs a public address to reach GitHub and S3 before it has
# earned the Elastic IP, so the template asks for a temporary one. It is
# reachable only on 443 and only from Cloudflare (security.tf).
resource "aws_launch_template" "web" {
  name                   = "theclamlife-web"
  description            = "Amazon Linux 2023 on Graviton. Converges from Git on first boot."
  update_default_version = true

  # Not an image ID. EC2 resolves this public parameter at every launch, so
  # each new instance starts from the newest Amazon Linux 2023 image and
  # this file never needs a weekly edit.
  image_id      = "resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"
  instance_type = local.instance_type

  user_data = base64encode(templatefile("${path.module}/first-boot.sh.tftpl", {
    region            = local.region
    group_name        = local.group_name
    lifecycle_hook    = local.lifecycle_hook
    eip_allocation_id = aws_eip.web.allocation_id
    repo_url          = var.repo_url
    repo_branch       = var.repo_branch
  }))

  iam_instance_profile {
    arn = aws_iam_instance_profile.web.arn
  }

  block_device_mappings {
    device_name = "/dev/xvda"

    ebs {
      volume_size           = 10
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  # Standard, not unlimited. A busy or runaway process slows the host down;
  # it cannot run up a bill. The price is a slow first boot, because a new
  # T4g instance starts with no CPU credits. Replacement launches the new
  # host before it stops the old one, so nobody waits for that boot.
  credit_specification {
    cpu_credits = "standard"
  }

  # IMDSv2 only, and a hop limit of one: a container sits one network hop
  # further away, so it cannot reach the instance role's credentials.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  monitoring {
    enabled = false
  }

  network_interfaces {
    device_index                = 0
    associate_public_ip_address = true
    delete_on_termination       = true
    security_groups             = [aws_security_group.web.id]
  }

  # Tags applied in the same call that creates the instance, so they are
  # already there when the first-boot script and the IAM conditions that
  # look for them run.
  tag_specifications {
    resource_type = "instance"
    tags          = local.instance_tags
  }

  tag_specifications {
    resource_type = "volume"
    tags          = local.instance_tags
  }

  tag_specifications {
    resource_type = "network-interface"
    tags          = local.instance_tags
  }
}

resource "aws_autoscaling_group" "web" {
  name                = local.group_name
  vpc_zone_identifier = aws_subnet.public[*].id

  # Always one instance. The maximum is two so that a replacement can start
  # before the old instance stops; nothing ever raises the desired count.
  min_size         = 1
  desired_capacity = 1
  max_size         = 2

  health_check_type         = "EC2"
  health_check_grace_period = 120
  default_instance_warmup   = 60

  # Patching by replacement: no instance lives longer than a week, and each
  # new one starts from the newest image. See ansible/roles/base.
  max_instance_lifetime = 604800

  # Terraform does not wait for the first instance. The apply workflow does,
  # with scripts/wait-for-host.sh, where a slow boot shows up as a clear
  # message instead of a Terraform timeout.
  wait_for_capacity_timeout = "0"

  launch_template {
    id      = aws_launch_template.web.id
    version = aws_launch_template.web.latest_version
  }

  # Launch before terminate, for every kind of replacement: weekly lifetime,
  # failed health check, or a new launch template version.
  instance_maintenance_policy {
    min_healthy_percentage = 100
    max_healthy_percentage = 200
  }

  # A new instance is not in service until its first-boot script says so.
  # If the script never reports, the instance is terminated and the group
  # tries again; the old instance keeps serving meanwhile. Thirty minutes
  # leaves room for a slow boot and for someone to log in and look.
  # This block is read only when the group is created; to change the hook
  # later, replace the group or manage the hook as its own resource.
  initial_lifecycle_hook {
    name                 = local.lifecycle_hook
    lifecycle_transition = "autoscaling:EC2_INSTANCE_LAUNCHING"
    heartbeat_timeout    = 1800
    default_result       = "ABANDON"
  }

  # A new launch template version (new first-boot script, new instance type)
  # replaces the instance in the same launch-before-terminate way.
  instance_refresh {
    strategy = "Rolling"

    preferences {
      min_healthy_percentage = 100
      max_healthy_percentage = 200
    }
  }

  tag {
    key                 = "Project"
    value               = local.project
    propagate_at_launch = false
  }

  # The first instance boots the moment the group exists. Everything its
  # first boot touches must be there first, including things Terraform would
  # not otherwise order before the group.
  depends_on = [
    aws_iam_role_policy.web,
    aws_iam_role_policy_attachment.web_ssm,
    aws_route_table_association.public,
    aws_vpc_security_group_egress_rule.https_out,
    aws_ssm_parameter.channel,
    aws_ssm_parameter.bucket,
  ]
}
