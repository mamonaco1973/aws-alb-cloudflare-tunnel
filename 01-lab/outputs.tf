# ==============================================================================
# OUTPUTS
# ==============================================================================
#
# validate.sh checks the lab with these and signs in as both users;
# apply.sh waits on the target group.
# ==============================================================================

output "fqdn" {
  value = local.fqdn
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

output "access_app_aud" {
  value = cloudflare_zero_trust_access_application.lab.aud
}

output "certificate_arn" {
  value = aws_acm_certificate.lab.arn
}

output "validation_record_name" {
  value = local.dvo.resource_record_name
}

output "validation_record_value" {
  value = local.dvo.resource_record_value
}

output "alb_dns_name" {
  value = aws_lb.alb.dns_name
}

output "alb_arn" {
  value = aws_lb.alb.arn
}

output "https_listener_arn" {
  value = aws_lb_listener.https.arn
}

output "target_group_arn" {
  value = aws_lb_target_group.web.arn
}

output "backend_instance_id" {
  value = aws_instance.backend.id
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
