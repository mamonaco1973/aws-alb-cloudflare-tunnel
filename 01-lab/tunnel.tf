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
# ROUTING: ONE RULE PER SITE, ALL ON THIS ONE TUNNEL
# ==============================================================================
#
# cloudflared reads each request's host name and takes the first rule
# that matches:
#
#   site1.<zone>/healthz  ->  site1's internal ALB, no token needed
#   site1.<zone>          ->  https://<site1's internal ALB>
#   site2.<zone>/healthz  ->  site2's internal ALB, no token needed
#   site2.<zone>          ->  https://<site2's internal ALB>
#   sftp.<zone>           ->  ssh://<the internal NLB>:22   (sftp.tf)
#   anything else         ->  404
#
# The /healthz rules are the public exception (see the end of access.tf).
# path is a regular expression on the URL path; ^/healthz$ matches that
# path alone, so /healthz/anything falls through to the site's main rule
# and its token check.
#
# Adding a site is one more rule (plus its DNS record and Access app); the
# tunnel, its token and the connector stay as they are.
#
# For each rule:
#
# service             where cloudflared sends the request: that site's
#                     internal ALB, by its own DNS name, which resolves
#                     to private addresses inside the VPC.
# origin_server_name  the name cloudflared asks for (SNI) and checks the
#                     ALB's certificate against. The ALB's DNS name is
#                     not on the ACM certificate; <site>.<zone> is. TLS
#                     verification stays on (no_tls_verify is false), so
#                     a wrong or expired certificate is refused.
# access              cloudflared itself requires a valid Access token
#                     (Cf-Access-Jwt-Assertion) for THAT site's Access
#                     application on every request, and refuses the rest.
#                     A token for site1 does not open site2.
#
# The last rule is the required catch-all.
# ==============================================================================

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "lab" {
  account_id = local.account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.lab.id

  config = {
    ingress = concat(
      flatten([
        for site, v in local.sites : [
          # The public exception, first so it wins: exactly /healthz,
          # no Access token required (Access bypasses this path and sends
          # none). The certificate is still checked.
          {
            hostname = v.fqdn
            path     = "^/healthz$"
            service  = "https://${aws_lb.alb[site].dns_name}"
            origin_request = {
              origin_server_name = v.fqdn
            }
          },
          # Everything else on the site: Access token required.
          {
            hostname = v.fqdn
            service  = "https://${aws_lb.alb[site].dns_name}"
            origin_request = {
              origin_server_name = v.fqdn
              access = {
                required  = true
                team_name = local.team_name
                aud_tag   = [cloudflare_zero_trust_access_application.lab[site].aud]
              }
            }
          },
        ]
      ]),
      [
        # SFTP: plain TCP to the internal NLB. ssh:// tells cloudflared to
        # carry the SSH stream as is; no certificate is involved (SSH has
        # its own keys). The Access token is still required.
        {
          hostname = local.sftp_fqdn
          service  = "ssh://${aws_lb.sftp.dns_name}:22"
          origin_request = {
            access = {
              required  = true
              team_name = local.team_name
              aud_tag   = [cloudflare_zero_trust_access_application.sftp.aud]
            }
          }
        },
        {
          service = "http_status:404"
        },
      ],
    )
  }
}

# ==============================================================================
# THE PUBLIC NAMES
# ==============================================================================
#
# <site>.<zone> CNAME <tunnel id>.cfargotunnel.com, proxied, for every
# site: all of them point at the SAME tunnel. Only a proxied record works
# for a tunnel: cfargotunnel.com names do not resolve to anything on the
# public internet. Cloudflare's edge answers for the name and forwards the
# request down the tunnel, where the rule above picks the site.
# ==============================================================================

resource "cloudflare_dns_record" "app" {
  for_each = local.sites

  zone_id = data.cloudflare_zone.zone.zone_id
  name    = each.value.fqdn
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.lab.id}.cfargotunnel.com"
  ttl     = 1
  proxied = true
  comment = "${each.key} of the aws-alb-cloudflare-tunnel lab"
}
