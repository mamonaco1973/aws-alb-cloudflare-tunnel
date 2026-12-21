# ==============================================================================
# THE CERTIFICATES: ONE PER SITE, FROM ACM
# ==============================================================================
#
# A free public certificate for each <site>.<zone>, validated through DNS.
# ACM answers each request with a CNAME record that has to appear in the
# domain's public DNS; until ACM can see it the certificate stays in
# PENDING_VALIDATION.
#
# The certificates live in us-east-1, the ALBs' region: an ALB can only
# use an ACM certificate from its own region.
#
# create_before_destroy: if a site's name changes, the new certificate is
# issued and moved onto the listener before the old one is deleted (ACM
# refuses to delete a certificate a listener still uses).
# ==============================================================================

resource "aws_acm_certificate" "lab" {
  for_each = local.sites

  domain_name       = each.value.fqdn
  validation_method = "DNS"

  tags = {
    Name = "alb-cft-${each.key}-cert"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# Each certificate names one host, so ACM gives each exactly one
# validation record.
locals {
  dvo = {
    for site, cert in aws_acm_certificate.lab :
    site => one(cert.domain_validation_options)
  }
}

# ==============================================================================
# THE VALIDATION RECORDS, AT CLOUDFLARE
# ==============================================================================
#
# ACM gives names and values as absolute names with a trailing dot; the
# Cloudflare API stores them without it, so the dot is trimmed here or
# every plan would show a change.
#
# proxied = false is required: a proxied CNAME is answered with Cloudflare
# addresses, never with the CNAME itself, and ACM would wait forever.
#
# The records stay for as long as the certificates exist: ACM renews
# through the same CNAMEs. Terraform deletes them on destroy, which also
# matters for the next run: ACM hands the same validation record to every
# certificate this account requests for the same name.
# ==============================================================================

resource "cloudflare_dns_record" "cert_validation" {
  for_each = local.sites

  zone_id = data.cloudflare_zone.zone.zone_id
  name    = trimsuffix(local.dvo[each.key].resource_record_name, ".")
  type    = local.dvo[each.key].resource_record_type
  content = trimsuffix(local.dvo[each.key].resource_record_value, ".")
  ttl     = 300
  proxied = false
  comment = "ACM validation for ${each.value.fqdn} (aws-alb-cloudflare-tunnel lab)"
}

# ==============================================================================
# WAIT FOR ISSUED
# ==============================================================================
#
# Blocks the apply until ACM reports each certificate ISSUED. The site's
# :443 listener takes its certificate ARN from here, so it is only created
# once the certificate can be used.
# ==============================================================================

resource "aws_acm_certificate_validation" "lab" {
  for_each = local.sites

  certificate_arn         = aws_acm_certificate.lab[each.key].arn
  validation_record_fqdns = [cloudflare_dns_record.cert_validation[each.key].name]

  timeouts {
    create = "30m"
  }
}
