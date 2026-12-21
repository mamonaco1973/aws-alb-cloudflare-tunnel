# ==============================================================================
# SFTP THROUGH THE SAME TUNNEL, BEHIND AN INTERNAL NLB
# ==============================================================================
#
#   sftp client --ProxyCommand: cloudflared access ssh--> Cloudflare Access
#     --> the same tunnel --> cloudflared connector --TCP 22--> internal
#     NLB --> SFTP server
#
# The web sites use HTTP routes; SFTP is plain TCP (SSH), so its tunnel
# route is ssh://<NLB>:22 (tunnel.tf) and the client side needs
# cloudflared too: "cloudflared access ssh" carries the SSH connection
# from the client's machine to Cloudflare, after Access has admitted it.
#
# The NLB is layer 4: it forwards TCP and knows nothing about SSH. TLS and
# certificates do not apply; SSH brings its own encryption and keys.
#
# One user, key only, locked into its own directory (scripts/sftp.sh.tpl).
# Its key pair is made by apply.sh with ssh-keygen in keys/ (git-ignored):
# only the PUBLIC key is read here, so the private key never enters
# Terraform state, the repo or AWS.
# ==============================================================================

variable "sftp_user" {
  description = "The SFTP server's only user"
  type        = string
  default     = "sftpuser"
}

locals {
  sftp_fqdn = "sftp.${var.zone_name}"

  # Missing only when destroying from a copy without keys/: the key then
  # does not matter.
  sftp_key_path   = "${path.module}/../keys/${var.sftp_user}.pub"
  sftp_public_key = fileexists(local.sftp_key_path) ? trimspace(file(local.sftp_key_path)) : ""
}

# ==============================================================================
# SECURITY GROUPS
# ==============================================================================
#
#   NLB          22, only from the connector's security group
#   SFTP server  22, only from the NLB's security group
#
# An NLB with a security group lets the targets refer to it, as the ALBs'
# backends do. It still forwards the connector's own address to the
# server (client IP preservation), which the server's logs show.
# ==============================================================================

resource "aws_security_group" "sftp_nlb" {
  name        = "alb-cft-sftp-nlb-sg"
  description = "SSH to the internal NLB from the connector only"
  vpc_id      = aws_vpc.lb_vpc.id

  ingress {
    description     = "SSH from cloudflared"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.connector.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "alb-cft-sftp-nlb-sg"
  }
}

resource "aws_security_group" "sftp" {
  name        = "alb-cft-sftp-sg"
  description = "SSH to the SFTP server from the NLB only"
  vpc_id      = aws_vpc.lb_vpc.id

  ingress {
    description     = "SSH from the NLB"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.sftp_nlb.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "alb-cft-sftp-sg"
  }
}

# ==============================================================================
# THE INTERNAL NLB
# ==============================================================================
#
# Layer 4, TCP 22 in, TCP 22 to the server. internal = true: private
# addresses only, reachable from the connector and nothing else.
# ==============================================================================

resource "aws_lb" "sftp" {
  name               = "alb-cft-sftp"
  load_balancer_type = "network"
  internal           = true
  security_groups    = [aws_security_group.sftp_nlb.id]
  subnets            = [aws_subnet.private_a.id, aws_subnet.private_b.id]

  tags = {
    Name = "alb-cft-sftp"
  }
}

resource "aws_lb_target_group" "sftp" {
  name     = "alb-cft-sftp"
  port     = 22
  protocol = "TCP"
  vpc_id   = aws_vpc.lb_vpc.id

  # A TCP check: the server accepts a connection on 22.
  health_check {
    protocol            = "TCP"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_target_group_attachment" "sftp" {
  target_group_arn = aws_lb_target_group.sftp.arn
  target_id        = aws_instance.sftp.id
  port             = 22
}

resource "aws_lb_listener" "sftp" {
  load_balancer_arn = aws_lb.sftp.arn
  port              = 22
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.sftp.arn
  }
}

# ==============================================================================
# THE SFTP SERVER
# ==============================================================================
#
# Ubuntu 26.04 with OpenSSH, in a private subnet with no public IP. It
# reuses the backends' role (SSM Session Manager only) for debugging.
# ==============================================================================

resource "aws_instance" "sftp" {
  ami                    = data.aws_ssm_parameter.ubuntu_26_04.value
  instance_type          = var.instance_type
  subnet_id              = aws_subnet.private_a.id
  vpc_security_group_ids = [aws_security_group.sftp.id]
  iam_instance_profile   = aws_iam_instance_profile.backend.name

  root_block_device {
    volume_type = "gp3"
    volume_size = 8
  }

  metadata_options {
    http_tokens = "required"
  }

  user_data_replace_on_change = true

  user_data = templatefile("${path.module}/scripts/sftp.sh.tpl", {
    sftp_user  = var.sftp_user
    public_key = local.sftp_public_key
  })

  tags = {
    Name = "alb-cft-sftp"
  }

  depends_on = [aws_route_table_association.private_a]

  lifecycle {
    ignore_changes = [ami]

    precondition {
      condition     = local.sftp_public_key != ""
      error_message = "keys/${var.sftp_user}.pub is missing: run ./apply.sh, which makes the key pair."
    }
  }
}

# ==============================================================================
# CLOUDFLARE: THE NAME, THE ACCESS APP, THE SERVICE TOKEN
# ==============================================================================
#
# sftp.<zone> is one more proxied CNAME to the SAME tunnel; tunnel.tf
# routes it to ssh://<NLB>:22.
#
# Access application for sftp.<zone>, evaluated in order:
#
#   1  the service token (Service Auth): for scripts and validate.sh, no
#      browser. cloudflared access ssh sends it with --service-token-id
#      and --service-token-secret (or the TUNNEL_SERVICE_TOKEN_ID and
#      TUNNEL_SERVICE_TOKEN_SECRET environment variables).
#   2  the Cognito group "allowed": for people. On the first connection
#      cloudflared opens a browser to sign in, then keeps the token.
#
# The tunnel route checks the Access token at the connector, as the web
# routes do, so an SSH connection that did not come through Access is
# refused before it reaches the NLB.
# ==============================================================================

resource "cloudflare_dns_record" "sftp" {
  zone_id = data.cloudflare_zone.zone.zone_id
  name    = local.sftp_fqdn
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.lab.id}.cfargotunnel.com"
  ttl     = 1
  proxied = true
  comment = "SFTP of the aws-alb-cloudflare-tunnel lab"
}

# A client ID and secret that stand in for a sign-in. The secret is in
# Terraform state (keep the state private) and is shown once, by
# terraform output; validate.sh passes it to cloudflared through the
# environment, never on a command line.
resource "cloudflare_zero_trust_access_service_token" "sftp" {
  account_id = local.account_id
  name       = "alb-cft sftp (validate.sh and scripts)"
  duration   = "8760h"
}

resource "cloudflare_zero_trust_access_policy" "sftp_token" {
  account_id = local.account_id
  name       = "alb-cft: sftp service token"
  decision   = "non_identity"

  include = [
    {
      service_token = {
        token_id = cloudflare_zero_trust_access_service_token.sftp.id
      }
    },
  ]
}

resource "cloudflare_zero_trust_access_application" "sftp" {
  account_id = local.account_id
  name       = "alb-cft sftp"
  type       = "self_hosted"
  domain     = local.sftp_fqdn

  allowed_idps              = [cloudflare_zero_trust_access_identity_provider.cognito.id]
  auto_redirect_to_identity = true
  session_duration          = "1h"
  app_launcher_visible      = false

  policies = [
    {
      id         = cloudflare_zero_trust_access_policy.sftp_token.id
      precedence = 1
    },
    {
      id         = cloudflare_zero_trust_access_policy.allowed_group.id
      precedence = 2
    },
  ]
}
