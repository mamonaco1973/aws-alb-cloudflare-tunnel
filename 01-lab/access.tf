# ==============================================================================
# CLOUDFLARE ACCESS: COGNITO AS THE LOGIN
# ==============================================================================
#
# A generic OIDC identity provider pointed at the user pool. The three
# URLs are Cognito's standard ones:
#
#   auth_url   the hosted login page's /oauth2/authorize
#   token_url  /oauth2/token, where Access trades the code for tokens
#   certs_url  the pool's public keys, to verify the ID token's signature
#
# claims asks Access to keep cognito:groups from the ID token, so the
# policy below can match on it. PKCE adds a one-time verifier to the code
# exchange; Cognito supports it for confidential clients too.
# ==============================================================================

locals {
  cognito_base = "https://${aws_cognito_user_pool_domain.lab.domain}.auth.us-east-1.amazoncognito.com"
}

resource "cloudflare_zero_trust_access_identity_provider" "cognito" {
  account_id = local.account_id
  name       = "Cognito (alb-cft lab)"
  type       = "oidc"

  config = {
    client_id     = aws_cognito_user_pool_client.access.id
    client_secret = aws_cognito_user_pool_client.access.client_secret
    auth_url      = "${local.cognito_base}/oauth2/authorize"
    token_url     = "${local.cognito_base}/oauth2/token"
    certs_url     = "https://cognito-idp.us-east-1.amazonaws.com/${aws_cognito_user_pool.lab.id}/.well-known/jwks.json"
    scopes        = ["openid", "email", "profile"]
    claims        = ["cognito:groups"]
    pkce_enabled  = true
  }
}

# ==============================================================================
# THE POLICY: MEMBERS OF THE COGNITO GROUP "allowed"
# ==============================================================================
#
# A reusable account-level policy. Signing in is not enough: the ID token
# from this identity provider must list "allowed" in cognito:groups.
# denied@<zone> signs in successfully and is still turned away.
# ==============================================================================

resource "cloudflare_zero_trust_access_policy" "allowed_group" {
  account_id = local.account_id
  name       = "alb-cft: Cognito group allowed"
  decision   = "allow"

  include = [
    {
      oidc = {
        identity_provider_id = cloudflare_zero_trust_access_identity_provider.cognito.id
        claim_name           = "cognito:groups"
        claim_value          = "allowed"
      }
    },
  ]
}

# ==============================================================================
# THE SECOND EXCEPTION: REQUESTS FROM THE VPC ITSELF
# ==============================================================================
#
# Anything inside the VPC that calls https://<site>.<zone>/ (a script on a
# backend, a monitor, another service) leaves through the NAT gateway, so
# Cloudflare sees the NAT gateway's public IP as the client address. This
# policy lets those requests in with no sign-in.
#
# Its decision is Service Auth ("non_identity"), not Bypass, on purpose:
#
#   bypass        Access steps aside and issues no token. The tunnel's
#                 main routes require an Access token (tunnel.tf), so
#                 cloudflared would refuse these requests.
#   non_identity  Access admits the request on a non-identity rule (here,
#                 the source IP), never shows a login page, and still
#                 issues the app's token, so cloudflared's check passes.
#
# The NAT gateway's address is an Elastic IP: it stays the same for the
# life of the lab. The policy is listed first on each site's app; anyone
# else falls through to the Cognito group policy.
#
# An IP rule trusts everything that leaves through that address, so keep
# it to egress you control. Here that is only this VPC's instances.
# ==============================================================================

resource "cloudflare_zero_trust_access_policy" "from_vpc" {
  account_id = local.account_id
  name       = "alb-cft: from the VPC (NAT gateway IP)"
  decision   = "non_identity"

  include = [
    {
      ip = {
        ip = "${aws_eip.nat.public_ip}/32"
      }
    },
  ]
}

# ==============================================================================
# THE APPLICATIONS, ONE PER SITE
# ==============================================================================
#
# A self-hosted app on each <site>.<zone>. Every request to that name has
# to carry a valid Access session for that app (its own CF_Authorization
# cookie); without one Cloudflare redirects to the login before anything
# reaches the tunnel.
#
# Both apps use the same reusable policy, so the "allowed" group opens
# both sites. Each could have its own policy instead (a different group
# per site); nothing else would change.
#
# Signing in to the second site is quick: Cognito still has a session
# from the first, so Access is sent straight back without a password
# prompt. Each site still gets its own Access session and token.
#
# allowed_idps + auto_redirect_to_identity: Cognito is the only login, so
# Access skips its "choose a login method" page and goes straight there.
#
# aud is generated by Cloudflare. tunnel.tf hands it to cloudflared,
# which then accepts only Access tokens issued for this app.
# ==============================================================================

resource "cloudflare_zero_trust_access_application" "lab" {
  for_each = local.sites

  account_id = local.account_id
  name       = "alb-cft ${each.key}"
  type       = "self_hosted"
  domain     = each.value.fqdn

  allowed_idps              = [cloudflare_zero_trust_access_identity_provider.cognito.id]
  auto_redirect_to_identity = true
  session_duration          = "1h"
  app_launcher_visible      = false

  # Evaluated in order: requests from the VPC first, then people.
  policies = [
    {
      id         = cloudflare_zero_trust_access_policy.from_vpc.id
      precedence = 1
    },
    {
      id         = cloudflare_zero_trust_access_policy.allowed_group.id
      precedence = 2
    },
  ]
}

# ==============================================================================
# THE EXCEPTION: /healthz IS PUBLIC
# ==============================================================================
#
# A second, path-specific Access application on each site, for
# <site>.<zone>/healthz only, with a Bypass policy for everyone. When
# several Access applications match a request, Cloudflare uses the most
# specific one, so:
#
#   https://<site>.<zone>/healthz        this app: Bypass, no sign-in
#   https://<site>.<zone>/healthz/...    this app too (a path covers what
#                                        is below it), but the tunnel
#                                        only routes /healthz itself
#                                        without a token (tunnel.tf), so
#                                        anything below it is refused
#   https://<site>.<zone>/ and the rest  the site's app above: sign-in
#
# Bypass means Access does not evaluate identity at all and adds no
# Cf-Access-Jwt-Assertion header. That is why the tunnel needs its own
# rule for this path: the site's main rule makes cloudflared demand that
# header and would refuse /healthz.
#
# Keep a bypassed path to things that are safe for anyone to see: here,
# "ok" plus the site and instance names.
# ==============================================================================

resource "cloudflare_zero_trust_access_policy" "public" {
  account_id = local.account_id
  name       = "alb-cft: public (bypass)"
  decision   = "bypass"

  include = [
    {
      everyone = {}
    },
  ]
}

resource "cloudflare_zero_trust_access_application" "healthz" {
  for_each = local.sites

  account_id           = local.account_id
  name                 = "alb-cft ${each.key} /healthz (public)"
  type                 = "self_hosted"
  domain               = "${each.value.fqdn}/healthz"
  app_launcher_visible = false

  policies = [
    {
      id         = cloudflare_zero_trust_access_policy.public.id
      precedence = 1
    },
  ]
}
