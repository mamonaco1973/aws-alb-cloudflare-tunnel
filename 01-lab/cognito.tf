# ==============================================================================
# COGNITO: THE IDENTITY PROVIDER
# ==============================================================================
#
# A user pool is a standard OpenID Connect provider, so Cloudflare Access
# can use it as a generic OIDC login (access.tf). Access runs the
# authorization code flow: it sends the browser to Cognito's hosted login
# page, Cognito sends it back to
#
#   https://<team>.cloudflareaccess.com/cdn-cgi/access/callback
#
# with a code, and Access exchanges the code (with the client secret) for
# an ID token. The token carries the user's email and their Cognito
# groups (cognito:groups), which the Access policy checks.
#
# Anyone can create an account on the hosted login page (self sign-up):
# Cognito emails a code to confirm the address, and the post-confirmation
# trigger (signup.tf) then puts the account in the "allowed" group, which
# is what the Access policy admits.
#
# Terraform also makes two users, so validate.sh can show both answers:
#
#   allowed@<zone>  member of the "allowed" group   -> reaches the app
#   denied@<zone>   signs in fine, in no group      -> Access says no
#
# Neither address needs to receive mail: Terraform creates them with
# permanent passwords and marks the email verified, and Cognito sends
# them nothing (message_action = SUPPRESS). Admin-created users never pass
# through sign-up confirmation, so the trigger leaves them alone.
# ==============================================================================

resource "random_id" "suffix" {
  byte_length = 3
}

resource "aws_cognito_user_pool" "lab" {
  name = "alb-cft-users"

  username_attributes = ["email"]

  # Self sign-up: the hosted login page shows a "Sign up" link. Cognito
  # sends the new address a verification code (auto_verified_attributes)
  # and the account can sign in once it is confirmed.
  admin_create_user_config {
    allow_admin_create_user_only = false
  }

  auto_verified_attributes = ["email"]

  # Cognito's own sender: no SES setup, mail from
  # no-reply@verificationemail.com, at most 50 emails a day per account.
  # Enough for a lab; production would send through SES.
  email_configuration {
    email_sending_account = "COGNITO_DEFAULT"
  }

  verification_message_template {
    default_email_option = "CONFIRM_WITH_CODE"
    email_subject        = "Your alb-cft lab verification code"
    email_message        = "Your verification code is {####}"
  }

  # Runs after a sign-up is confirmed: adds the user to "allowed".
  lambda_config {
    post_confirmation = aws_lambda_function.post_confirmation.arn
  }

  password_policy {
    minimum_length    = 12
    require_lowercase = true
    require_uppercase = true
    require_numbers   = true
    require_symbols   = false
  }

  schema {
    name                = "email"
    attribute_data_type = "String"
    required            = true
    mutable             = true
  }
}

# ------------------------------------------------------------------------------
# Hosted login page
# ------------------------------------------------------------------------------
# An AWS-provided prefix domain: https://alb-cft-<hex>.auth.us-east-1.
# amazoncognito.com. managed_login_version = 1 is the classic hosted UI,
# a plain HTML form that validate.sh can sign in through with curl; the
# newer managed login (version 2) is a JavaScript app.
# ------------------------------------------------------------------------------

resource "aws_cognito_user_pool_domain" "lab" {
  domain                = "alb-cft-${random_id.suffix.hex}"
  user_pool_id          = aws_cognito_user_pool.lab.id
  managed_login_version = 1
}

# ------------------------------------------------------------------------------
# App client for Cloudflare Access
# ------------------------------------------------------------------------------
# Confidential (generate_secret): Access exchanges the code for tokens
# server to server, so the browser never sees a token or the secret.
# ------------------------------------------------------------------------------

resource "aws_cognito_user_pool_client" "access" {
  name         = "cloudflare-access"
  user_pool_id = aws_cognito_user_pool.lab.id

  generate_secret = true

  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_flows                  = ["code"]
  allowed_oauth_scopes                 = ["openid", "email", "profile"]
  supported_identity_providers         = ["COGNITO"]

  callback_urls = ["https://${local.team_domain}/cdn-cgi/access/callback"]
}

# ==============================================================================
# THE GROUP AND THE TWO USERS
# ==============================================================================

resource "aws_cognito_user_group" "allowed" {
  name         = "allowed"
  user_pool_id = aws_cognito_user_pool.lab.id
  description  = "May use the app behind Cloudflare Access"
}

locals {
  lab_users = {
    allowed = "allowed@${var.zone_name}"
    denied  = "denied@${var.zone_name}"
  }
}

# Letters and digits only, so the passwords paste anywhere and need no
# quoting in a shell.
resource "random_password" "user" {
  for_each = local.lab_users

  length      = 16
  special     = false
  min_upper   = 2
  min_lower   = 2
  min_numeric = 2
}

resource "aws_cognito_user" "lab" {
  for_each = local.lab_users

  user_pool_id   = aws_cognito_user_pool.lab.id
  username       = each.value
  password       = random_password.user[each.key].result
  message_action = "SUPPRESS"

  attributes = {
    email          = each.value
    email_verified = "true"
  }
}

resource "aws_cognito_user_in_group" "allowed" {
  user_pool_id = aws_cognito_user_pool.lab.id
  group_name   = aws_cognito_user_group.allowed.name
  username     = aws_cognito_user.lab["allowed"].username
}
