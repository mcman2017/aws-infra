# A small VPC of its own, so nothing here depends on, or leaks into, the
# account's default network. Two public subnets in two zones. No private
# subnets and no NAT gateway: the only machine is a public web server, and a
# NAT gateway alone would cost more than everything else here put together.

# Not every zone offers Graviton instances, and zone letters map to different
# data centres in every account. Ask which zones offer the type instead of
# guessing, then take the first two.
data "aws_ec2_instance_type_offerings" "web" {
  location_type = "availability-zone"

  filter {
    name   = "instance-type"
    values = [local.instance_type]
  }
}

locals {
  zones = slice(sort(data.aws_ec2_instance_type_offerings.web.locations), 0, 2)
}

resource "aws_vpc" "main" {
  cidr_block = "10.42.0.0/24"

  tags = {
    Name = local.project
  }
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = local.project
  }
}

# Instances do not get a public address from the subnet. The launch template
# asks for one explicitly, so a public address here is always a decision.
resource "aws_subnet" "public" {
  count = 2

  vpc_id            = aws_vpc.main.id
  availability_zone = local.zones[count.index]
  cidr_block        = cidrsubnet(aws_vpc.main.cidr_block, 2, count.index)

  tags = {
    Name = "${local.project}-public-${local.zones[count.index]}"
  }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = {
    Name = "${local.project}-public"
  }
}

resource "aws_route_table_association" "public" {
  count = 2

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}
