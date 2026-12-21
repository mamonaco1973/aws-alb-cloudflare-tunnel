# ==============================================================================
# BACKEND ROLE
# ==============================================================================
#
# SSM Session Manager only, so the instance can be reached for debugging
# without SSH or a public IP. The backend needs nothing else from AWS.
# ==============================================================================

resource "aws_iam_role" "backend" {
  name = "alb-cft-backend-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.backend.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "backend" {
  name = "alb-cft-backend-profile"
  role = aws_iam_role.backend.name
}

# ==============================================================================
# BACKEND
# ==============================================================================
#
# One Ubuntu 26.04 instance running NGINX on HTTPS in a private subnet with
# no public IP, using a ten-year self-signed certificate it makes at boot
# (see scripts/backend.sh.tpl for why that is fine here). It serves one
# page showing both TLS hops, and a /health path for the target group.
# ==============================================================================

# The AMI lookup is in main.tf, shared with the connector.
resource "aws_instance" "backend" {
  ami                    = data.aws_ssm_parameter.ubuntu_26_04.value
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.private_a.id
  vpc_security_group_ids = [aws_security_group.backend.id]
  iam_instance_profile   = aws_iam_instance_profile.backend.name

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
  }

  metadata_options {
    http_tokens = "required"
  }

  # cloud-init only runs user data on first boot, so a change rebuilds the
  # instance.
  user_data_replace_on_change = true

  user_data = templatefile("${path.module}/scripts/backend.sh.tpl", {
    fqdn = local.fqdn
  })

  tags = {
    Name = "alb-cft-backend"
  }

  # User data needs the NAT route for apt as soon as the instance boots.
  depends_on = [aws_route_table_association.private_a]

  # A newer AMI later on should not rebuild a running lab.
  lifecycle {
    ignore_changes = [ami]
  }
}
