# What the host itself may do. The list is short enough to read aloud:
# be managed by Systems Manager, read its own parameters, create each site's
# TLS key once, read releases, take the one Elastic IP, and report to its own
# group.

resource "aws_iam_role" "web" {
  name        = "theclamlife-web"
  description = "Instance role of the theclamlife web host."

  # The apply role cannot create a role without this boundary. Whatever is
  # attached below, the role can never do more than the boundary allows.
  permissions_boundary = "arn:${local.partition}:iam::${local.account_id}:policy/theclamlife-boundary"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "ec2.amazonaws.com" }
        Action    = "sts:AssumeRole"
      },
    ]
  })
}

# Session Manager and Run Command. This is what replaces SSH. The managed
# policy also allows reading any parameter in the account; the boundary
# narrows that to /theclamlife/.
resource "aws_iam_role_policy_attachment" "web_ssm" {
  role       = aws_iam_role.web.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# The wildcards below are a release prefix, "any instance carrying the project
# tag", "any network interface" and "the account's Parameter Store key". Each
# is the narrowest form the service accepts for that call.
resource "aws_iam_role_policy" "web" {
  name = "theclamlife-web"
  role = aws_iam_role.web.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadOwnParameters"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter", "ssm:GetParameters"]
        Resource = "${local.ssm_arn}:parameter/theclamlife/*"
      },
      {
        # The host generates a TLS key for each site and stores it, with the
        # signing request, so that its replacement finds the same keys. The
        # names are spelled out per site: a site that is not in sites.yml
        # cannot be given a key.
        Sid    = "CreateTlsKeysAndRequests"
        Effect = "Allow"
        Action = "ssm:PutParameter"
        Resource = flatten([
          for site in keys(local.sites) : [
            "${local.ssm_arn}:parameter/theclamlife/tls/${site}/key",
            "${local.ssm_arn}:parameter/theclamlife/tls/${site}/csr",
          ]
        ])
      },
      {
        # Create, never replace. A compromised or confused host cannot swap
        # a key under a running site. Rotation is a human deleting the
        # parameters first (docs/runbooks/rebuild.md).
        Sid       = "NeverOverwriteAParameter"
        Effect    = "Deny"
        Action    = "ssm:PutParameter"
        Resource  = "*"
        Condition = { StringEquals = { "ssm:Overwrite" = "true" } }
      },
      {
        # The key is a SecureString under the account's default Parameter
        # Store key. Usable only through Parameter Store, never directly.
        Sid       = "EncryptAndDecryptThroughParameterStore"
        Effect    = "Allow"
        Action    = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
        Resource  = "arn:${local.partition}:kms:${local.region}:${local.account_id}:key/*"
        Condition = { StringEquals = { "kms:ViaService" = "ssm.${local.region}.amazonaws.com" } }
      },
      {
        Sid      = "ReadReleases"
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "arn:${local.partition}:s3:::${var.artifact_bucket}/releases/*"
      },
      {
        # Three statements because one call names three resources: this
        # address, onto an instance of this project, through its interface.
        Sid      = "TakeTheOneAddress"
        Effect   = "Allow"
        Action   = "ec2:AssociateAddress"
        Resource = "${local.ec2_arn}:elastic-ip/${aws_eip.web.allocation_id}"
      },
      {
        Sid       = "OntoAProjectInstance"
        Effect    = "Allow"
        Action    = "ec2:AssociateAddress"
        Resource  = "${local.ec2_arn}:instance/*"
        Condition = { StringEquals = { "aws:ResourceTag/Project" = local.project } }
      },
      {
        Sid      = "ThroughItsNetworkInterface"
        Effect   = "Allow"
        Action   = "ec2:AssociateAddress"
        Resource = "${local.ec2_arn}:network-interface/*"
      },
      {
        # Finish its own launch, and ask to be replaced when it cannot serve.
        Sid      = "ReportToItsOwnGroup"
        Effect   = "Allow"
        Action   = ["autoscaling:CompleteLifecycleAction", "autoscaling:SetInstanceHealth"]
        Resource = "arn:${local.partition}:autoscaling:${local.region}:${local.account_id}:autoScalingGroup:*:autoScalingGroupName/${local.group_name}"
      },
    ]
  })
}

resource "aws_iam_instance_profile" "web" {
  name = "theclamlife-web"
  role = aws_iam_role.web.name
}
