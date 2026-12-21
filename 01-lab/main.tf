# ==============================================================================
# THE WHOLE LAB, IN ONE APPLY
# ==============================================================================
#
# Two web sites, site1.<zone> and site2.<zone> (var.sites), each with its
# own certificate, internal ALB, backend and Access application, all
# published through ONE tunnel and ONE connector:
#
#   ACM certificate per site, validated at Cloudflare        (cert.tf)
#   VPC, private subnets, NAT gateway, security groups       (network.tf)
#   NGINX backend per site, on HTTPS, private subnet         (backend.tf)
#   internal ALB per site, :443 with its ACM certificate     (alb.tf)
#   Cloudflare Tunnel, its route, the cloudflared connector  (tunnel.tf)
#   Cognito user pool, app client, two lab users             (cognito.tf)
#   Cloudflare Access: Cognito as OIDC login, app, policy    (access.tf)
#   self sign-up: post-confirmation Lambda adds to the group (signup.tf)
#
# Nothing in AWS accepts a connection from the internet. The connector
# dials out to Cloudflare and keeps the tunnel open; Cloudflare sends
# requests for each site's name back down it, but only after Cloudflare
# Access has signed the visitor in through Cognito and the policy has
# allowed them:
#
#   browser -> Cloudflare edge -> Access (Cognito login, policy)
#           -> tunnel -> cloudflared -> internal ALB -> NGINX
#
# cloudflared checks the ALB's ACM certificate on the way, so the
# certificate still proves the origin is the real one, and it checks the
# Access token on every request, so the tunnel refuses anything Access
# did not sign.
# ==============================================================================

terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.30"
    }
    random = {
      source = "hashicorp/random"
    }
    archive = {
      source = "hashicorp/archive"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

# Reads CLOUDFLARE_API_TOKEN from the environment, so the token is never
# in a .tf file, a tfvars file or the state. check_env.sh lists the
# permissions it needs and tests them before apply.
provider "cloudflare" {}

# ==============================================================================
# INPUTS
# ==============================================================================

variable "zone_name" {
  description = "Existing Cloudflare zone. Set in lab.env."
  type        = string
}

variable "sites" {
  description = "Host labels of the web sites; each becomes <label>.<zone>"
  type        = list(string)
  default     = ["site1", "site2"]
}

variable "instance_type" {
  description = "Instance size for the backend and the connector"
  type        = string
  default     = "t3.micro"
}

variable "cloudflared_version" {
  description = "cloudflare/cloudflared image tag the connector runs"
  type        = string
  default     = "2026.12.2"
}

locals {
  # One entry per site. Backends alternate between the two private
  # subnets (and so the two Availability Zones); the accent colour tells
  # the demo pages apart.
  accents = ["#3fb950", "#58a6ff", "#d29922", "#f778ba"]
  sites = {
    for i, name in var.sites : name => {
      fqdn   = "${name}.${var.zone_name}"
      subnet = i % 2 == 0 ? aws_subnet.private_a.id : aws_subnet.private_b.id
      accent = local.accents[i % length(local.accents)]
    }
  }

  account_id = data.cloudflare_zone.zone.account.id

  # <team>.cloudflareaccess.com: Cognito sends users back here, and
  # cloudflared checks Access tokens against this team.
  team_domain = data.cloudflare_zero_trust_organization.org.auth_domain
  team_name   = split(".", local.team_domain)[0]
}

# Looked up, never managed: destroy leaves the zone, its other records and
# the Zero Trust organization alone.
data "cloudflare_zone" "zone" {
  filter = {
    name = var.zone_name
  }
}

data "cloudflare_zero_trust_organization" "org" {
  account_id = data.cloudflare_zone.zone.account.id
}

# Ubuntu 26.04 for the backend and the connector.
data "aws_ssm_parameter" "ubuntu_26_04" {
  name = "/aws/service/canonical/ubuntu/server/26.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}
