# ==============================================================================
# INTERNAL APPLICATION LOAD BALANCER
# ==============================================================================
#
#   HTTPS:443  ACM certificate, TLS ends here  ->  HTTPS:443 backend
#
# internal = true: the ALB gets private addresses only, in the private
# subnets, and its DNS name resolves to those. The only client is the
# cloudflared connector in the same VPC.
#
# An ACM public certificate works on an internal ALB: ACM only cares that
# the name was validated, not where the certificate is used. cloudflared
# connects to the ALB's own DNS name but asks for <host>.<zone> (SNI) and
# checks the certificate against that name, so the ACM certificate still
# proves this is the real origin. ACM keeps its private key: it never
# leaves AWS.
#
# There is no :80 listener. Nothing reaches the ALB except the tunnel,
# and the tunnel always speaks HTTPS to it.
# ==============================================================================

resource "aws_lb" "alb" {
  name               = "alb-cft"
  load_balancer_type = "application"
  internal           = true
  security_groups    = [aws_security_group.alb.id]
  subnets            = [aws_subnet.private_a.id, aws_subnet.private_b.id]

  tags = {
    Name = "alb-cft"
  }
}

# ------------------------------------------------------------------------------
# Target group: HTTPS to the backend
# ------------------------------------------------------------------------------
# The ALB opens a new TLS connection to the backend, which presents its own
# long-lived self-signed certificate. The ALB encrypts to it but does not
# validate it, so nothing has to be trusted or renewed on this hop.
# ------------------------------------------------------------------------------

resource "aws_lb_target_group" "web" {
  name     = "alb-cft-web"
  port     = 443
  protocol = "HTTPS"
  vpc_id   = aws_vpc.lb_vpc.id

  health_check {
    protocol            = "HTTPS"
    path                = "/health"
    matcher             = "200"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_target_group_attachment" "web" {
  target_group_arn = aws_lb_target_group.web.arn
  target_id        = aws_instance.backend.id
  port             = 443
}

# ------------------------------------------------------------------------------
# HTTPS listener
# ------------------------------------------------------------------------------
# The certificate ARN comes from aws_acm_certificate_validation, so the
# listener waits until it is ISSUED: a listener refuses a pending one.
#
# TLS13-1-2-Res-PQ-2025-09 adds hybrid ML-KEM key exchange to AWS's
# recommended policy. cloudflared is a Go program, and Go has offered
# X25519MLKEM768 by default since 1.24, so the connector-to-ALB hop can
# be post-quantum too.
# ------------------------------------------------------------------------------

resource "aws_lb_listener" "https" {
  load_balancer_arn = aws_lb.alb.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09"
  certificate_arn   = aws_acm_certificate_validation.lab.certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web.arn
  }
}
