# ==============================================================================
# OUTPUTS
# ==============================================================================
#
# validate.sh checks the lab with these and signs in as both users;
# apply.sh waits on the target groups.
# ==============================================================================

# One entry per site, with everything validate.sh checks for it.
output "sites" {
  value = {
    for site, v in local.sites : site => {
      fqdn                    = v.fqdn
      access_app_aud          = cloudflare_zero_trust_access_application.lab[site].aud
      certificate_arn         = aws_acm_certificate.lab[site].arn
      validation_record_name  = local.dvo[site].resource_record_name
      validation_record_value = local.dvo[site].resource_record_value
      alb_dns_name            = aws_lb.alb[site].dns_name
      alb_arn                 = aws_lb.alb[site].arn
      https_listener_arn      = aws_lb_listener.https[site].arn
      target_group_arn        = aws_lb_target_group.web[site].arn
      backend_instance_id     = aws_instance.backend[site].id
    }
  }
}

# The address Cloudflare sees for anything in the VPC (the from_vpc
# policy admits it).
output "nat_public_ip" {
  value = aws_eip.nat.public_ip
}

output "zone_id" {
  value = data.cloudflare_zone.zone.zone_id
}

output "account_id" {
  value = local.account_id
}

output "team_domain" {
  value = local.team_domain
}

output "tunnel_id" {
  value = cloudflare_zero_trust_tunnel_cloudflared.lab.id
}

output "connector_instance_id" {
  value = aws_instance.connector.id
}

output "cognito_domain" {
  value = "${aws_cognito_user_pool_domain.lab.domain}.auth.us-east-1.amazoncognito.com"
}

output "user_pool_id" {
  value = aws_cognito_user_pool.lab.id
}

# The lab users' sign-in details. Sensitive keeps them out of the apply
# log; validate.sh reads them with terraform output -json and prints them
# for you to use in a browser.
output "lab_users" {
  value = {
    for k, email in local.lab_users : k => {
      email    = email
      password = random_password.user[k].result
    }
  }
  sensitive = true
}

# For validate.sh's sign-up test: the Cognito SignUp API needs a
# SECRET_HASH computed with the client secret, because the client has
# one.
output "app_client_id" {
  value = aws_cognito_user_pool_client.access.id
}

output "app_client_secret" {
  value     = aws_cognito_user_pool_client.access.client_secret
  sensitive = true
}

# SFTP: everything a client and validate.sh need, except the private key
# (keys/, made by apply.sh) and the service token's secret (below).
output "sftp" {
  value = {
    fqdn             = local.sftp_fqdn
    user             = var.sftp_user
    nlb_dns_name     = aws_lb.sftp.dns_name
    nlb_arn          = aws_lb.sftp.arn
    target_group_arn = aws_lb_target_group.sftp.arn
    instance_id      = aws_instance.sftp.id
    token_client_id  = cloudflare_zero_trust_access_service_token.sftp.client_id
  }
}

output "sftp_token_secret" {
  value     = cloudflare_zero_trust_access_service_token.sftp.client_secret
  sensitive = true
}
