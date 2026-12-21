# ==============================================================================
# CLOUDFLARE TUNNEL
# ==============================================================================
#
# A named tunnel in the Cloudflare account. config_src = "cloudflare"
# means its routing rules live at Cloudflare (the _config resource below)
# rather than in a file on the connector, so the connector only needs
# the tunnel token to start.
#
# The tunnel itself has no address. cloudflared connects out to
# Cloudflare from inside the VPC (four connections, to two Cloudflare
# data centers) and Cloudflare sends requests back down them.
# ==============================================================================

resource "cloudflare_zero_trust_tunnel_cloudflared" "lab" {
  account_id = local.account_id
  name       = "alb-cft"
  config_src = "cloudflare"
}

# The token cloudflared starts with: the account, the tunnel ID and the
# tunnel secret in one string. Anyone holding it can run a connector for
# this tunnel, so it goes to the connector through SSM Parameter Store
# (connector.tf), not through user data.
data "cloudflare_zero_trust_tunnel_cloudflared_token" "lab" {
  account_id = local.account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.lab.id
}

# ==============================================================================
# ROUTING: <host>.<zone> -> THE INTERNAL ALB
# ==============================================================================
#
# service             where cloudflared sends the request: the internal
#                     ALB's own DNS name, which resolves to private
#                     addresses inside the VPC.
# origin_server_name  the name cloudflared asks for (SNI) and checks the
#                     ALB's certificate against. The ALB's DNS name is
#                     not on the ACM certificate; <host>.<zone> is. TLS
#                     verification stays on (no_tls_verify is false), so
#                     a wrong or expired certificate is refused.
# access              cloudflared itself requires a valid Access token
#                     (Cf-Access-Jwt-Assertion) for this application on
#                     every request, and refuses the rest. Access already
#                     blocks unauthenticated visitors at the edge; this
#                     makes the origin check it too.
#
# The last rule is the required catch-all: any other host name that
# reaches this tunnel gets a 404.
# ==============================================================================

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "lab" {
  account_id = local.account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.lab.id

  config = {
    ingress = [
      {
        hostname = local.fqdn
        service  = "https://${aws_lb.alb.dns_name}"
        origin_request = {
          origin_server_name = local.fqdn
          access = {
            required  = true
            team_name = local.team_name
            aud_tag   = [cloudflare_zero_trust_access_application.lab.aud]
          }
        }
      },
      {
        service = "http_status:404"
      },
    ]
  }
}

# ==============================================================================
# THE PUBLIC NAME
# ==============================================================================
#
# <host>.<zone> CNAME <tunnel id>.cfargotunnel.com, proxied. Only a
# proxied record works for a tunnel: cfargotunnel.com names do not
# resolve to anything on the public internet. Cloudflare's edge answers
# for the name and forwards the request down the tunnel.
# ==============================================================================

resource "cloudflare_dns_record" "app" {
  zone_id = data.cloudflare_zone.zone.zone_id
  name    = local.fqdn
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.lab.id}.cfargotunnel.com"
  ttl     = 1
  proxied = true
  comment = "Tunnel for the aws-alb-cloudflare-tunnel lab"
}
