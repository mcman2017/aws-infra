# The firewall. In: HTTPS from Cloudflare and nothing else. No port 80,
# because Cloudflare redirects plain HTTP at its edge. No port 22, because
# access is through Systems Manager, which the host reaches outbound.

resource "aws_security_group" "web" {
  name        = "theclamlife-web"
  description = "Origin for the sites in sites.yml. HTTPS from Cloudflare in, HTTPS out."
  vpc_id      = aws_vpc.main.id

  tags = {
    Name = "theclamlife-web"
  }
}

resource "aws_vpc_security_group_ingress_rule" "cloudflare_https" {
  for_each = var.cloudflare_ipv4_cidrs

  security_group_id = aws_security_group.web.id
  description       = "HTTPS from Cloudflare"
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# Out: TCP 443 to anywhere, and that is all. Everything the host talks to is
# HTTPS: the Amazon Linux repositories, the container registry, GitHub, S3 and
# Systems Manager. Those sit behind large address sets that change, so the
# rule narrows the port and protocol rather than the destination. DNS, the
# instance metadata service and time sync use link-local addresses that
# security groups do not filter, so they need no rule.
#
# The scanner flags any egress rule open to every address, which is right as
# a default. The line below accepts that one finding for this one rule.
#trivy:ignore:AVD-AWS-0104
resource "aws_vpc_security_group_egress_rule" "https_out" {
  security_group_id = aws_security_group.web.id
  description       = "HTTPS to package repositories, the registry, GitHub, S3 and Systems Manager"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# Every VPC comes with a default group that lets its members talk to each
# other freely. Adopting it with no rules empties it, so attaching it to
# something by accident grants nothing.
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id
}
