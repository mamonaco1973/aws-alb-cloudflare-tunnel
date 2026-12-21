# ==============================================================================
# THE TUNNEL TOKEN, IN SSM PARAMETER STORE
# ==============================================================================
#
# The connector needs the tunnel token to start. User data would be the
# easy way to hand it over, but anyone allowed ec2:DescribeInstanceAttribute
# can read user data. A SecureString parameter is encrypted with the
# account's aws/ssm key and readable only by principals granted
# ssm:GetParameter on it: here, just the connector's role.
#
# The token is still in Terraform state, as every secret Terraform makes
# is. Keep the state private.
# ==============================================================================

resource "aws_ssm_parameter" "tunnel_token" {
  name  = "/alb-cft/tunnel-token"
  type  = "SecureString"
  value = data.cloudflare_zero_trust_tunnel_cloudflared_token.lab.token

  tags = {
    Name = "alb-cft-tunnel-token"
  }
}

# ==============================================================================
# CONNECTOR ROLE
# ==============================================================================
#
# SSM Session Manager for debugging, plus reading that one parameter.
# Decrypting with the AWS managed aws/ssm key needs no KMS permission in
# the role: the key's own policy allows any principal in the account to
# use it through SSM.
# ==============================================================================

resource "aws_iam_role" "connector" {
  name = "alb-cft-connector-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "connector_ssm" {
  role       = aws_iam_role.connector.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "connector_token" {
  name = "read-tunnel-token"
  role = aws_iam_role.connector.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "ssm:GetParameter"
      Resource = aws_ssm_parameter.tunnel_token.arn
    }]
  })
}

resource "aws_iam_instance_profile" "connector" {
  name = "alb-cft-connector-profile"
  role = aws_iam_role.connector.name
}

# ==============================================================================
# CONNECTOR
# ==============================================================================
#
# One Ubuntu 26.04 instance running cloudflared in Docker, in a private
# subnet with no public IP and no inbound rule. At boot it reads the token
# from SSM, installs Docker and Compose, and starts the cloudflared
# container from /opt/cloudflared/compose.yaml; cloudflared then dials
# Cloudflare through the NAT gateway (which also carries the image pull
# from Docker Hub).
#
# One connector is a single point of failure. For high availability run
# two or more with the same token, in different Availability Zones:
# Cloudflare spreads requests across every connector of a tunnel.
# ==============================================================================

resource "aws_instance" "connector" {
  ami                    = data.aws_ssm_parameter.ubuntu_26_04.value
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.private_b.id
  vpc_security_group_ids = [aws_security_group.connector.id]
  iam_instance_profile   = aws_iam_instance_profile.connector.name

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
  }

  metadata_options {
    http_tokens = "required"
  }

  user_data_replace_on_change = true

  # Only the parameter's name goes in user data, never the token.
  user_data = templatefile("${path.module}/scripts/connector.sh.tpl", {
    token_parameter     = aws_ssm_parameter.tunnel_token.name
    cloudflared_version = var.cloudflared_version
  })

  tags = {
    Name = "alb-cft-connector"
  }

  # The NAT route for the downloads, and the role policy for the token,
  # must exist before the first boot.
  depends_on = [
    aws_route_table_association.private_b,
    aws_iam_role_policy.connector_token,
  ]

  lifecycle {
    ignore_changes = [ami]
  }
}
