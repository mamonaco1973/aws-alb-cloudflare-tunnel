# ==============================================================================
# THE CERTIFICATE: REQUESTED FROM ACM
# ==============================================================================
#
# A free public certificate for <host>.<zone>, validated through DNS. ACM
# answers the request with a CNAME record that has to appear in the
# domain's public DNS; until ACM can see it the certificate stays in
# PENDING_VALIDATION.
#
# The certificate lives in us-east-1, the ALB's region: an ALB can only use
# an ACM certificate from its own region.
#
# create_before_destroy: if the name ever changes, the new certificate is
# issued and moved onto the listener before the old one is deleted (ACM
# refuses to delete a certificate a listener still uses).
# ==============================================================================

resource "aws_acm_certificate" "lab" {
  domain_name       = local.fqdn
  validation_method = "DNS"

  tags = {
    Name = "alb-cft-cert"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# ==============================================================================
# THE VALIDATION RECORD, AT CLOUDFLARE
# ==============================================================================
#
# One record per name on the certificate (here there is only one). ACM
# gives names and values as absolute names with a trailing dot; the
# Cloudflare API stores them without it, so the dot is trimmed here or
# every plan would show a change.
#
# proxied = false is required: a proxied CNAME is answered with Cloudflare
# addresses, never with the CNAME itself, and ACM would wait forever.
#
# The record has to stay for as long as the certificate exists: ACM renews
# through the same CNAME. Terraform deletes it on destroy, which also
# matters for the next run: ACM hands the same validation record to every
# certificate this account requests for the same name.
# ==============================================================================

resource "cloudflare_dns_record" "cert_validation" {
  for_each = {
    for dvo in aws_acm_certificate.lab.domain_validation_options :
    dvo.domain_name => {
      name   = trimsuffix(dvo.resource_record_name, ".")
      type   = dvo.resource_record_type
      record = trimsuffix(dvo.resource_record_value, ".")
    }
  }

  zone_id = data.cloudflare_zone.zone.zone_id
  name    = each.value.name
  type    = each.value.type
  content = each.value.record
  ttl     = 300
  proxied = false
  comment = "ACM validation for ${local.fqdn} (aws-alb-cloudflare-tunnel lab)"
}

# ==============================================================================
# WAIT FOR ISSUED
# ==============================================================================
#
# Not a resource in AWS: it only blocks the apply until ACM reports the
# certificate ISSUED (usually a few minutes after the record appears).
# The :443 listener takes its certificate ARN from here, so the listener
# is only created once the certificate can be used.
# ==============================================================================

resource "aws_acm_certificate_validation" "lab" {
  certificate_arn = aws_acm_certificate.lab.arn
  validation_record_fqdns = [
    for r in cloudflare_dns_record.cert_validation : r.name
  ]

  timeouts {
    create = "30m"
  }
}

# The single validation record, for outputs.tf and validate.sh.
locals {
  dvo = one(aws_acm_certificate.lab.domain_validation_options)
}
