#!/bin/bash
# ==============================================================================
# apply.sh — build the Cloudflare Tunnel + Access + Cognito lab, end to end
#
# One terraform apply does everything, with no manual steps:
#
#   1  requests an ACM certificate for each site (site1.<zone>,
#      site2.<zone>) and validates it through a DNS-only CNAME in the
#      Cloudflare zone
#   2  builds the VPC (nothing listening on the internet) and, per site,
#      an NGINX backend and an internal ALB with the certificate on :443
#   3  creates the Cognito user pool, its hosted login, an app client and
#      two lab users (one in the "allowed" group, one not)
#   4  adds Cognito to Cloudflare Access as an OIDC login, with an
#      application per site and a policy for the "allowed" group
#   5  creates ONE Cloudflare Tunnel with a route per site, a proxied
#      CNAME per site (all to the same tunnel), and the cloudflared
#      connector that opens it
#
# The script then waits for the backend to pass the health check and runs
# validate.sh, which signs in as both users.
#
# Needs CLOUDFLARE_API_TOKEN in the environment (see check_env.sh).
# Idempotent: a rerun changes nothing.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

export AWS_DEFAULT_REGION="us-east-1"
# AWS_REGION, if set in the caller's shell, overrides AWS_DEFAULT_REGION.
export AWS_REGION="us-east-1"

# The zone and host names, shared by every script and Terraform.
source ./lab.env

./check_env.sh

# ==============================================================================
# THE SFTP USER'S KEY PAIR
# ==============================================================================
#
# Made here, on this machine, once: keys/<user> (private) and
# keys/<user>.pub. Terraform reads only the .pub file and puts it on the
# SFTP server, so the private key never leaves keys/ (git-ignored), and is
# never in Terraform state or AWS. A rerun keeps the existing pair.
# ==============================================================================

sftp_user="sftpuser"
if [[ ! -f "keys/${sftp_user}" ]]; then
  echo "NOTE: Making the SFTP key pair in keys/${sftp_user}."
  install -d -m 700 keys
  ssh-keygen -q -t ed25519 -N "" -C "${sftp_user}@alb-cft-lab" \
    -f "keys/${sftp_user}"
fi

# ==============================================================================
# BUILD
# ==============================================================================

echo "NOTE: Building the lab: sites, Cognito, Access, one tunnel."

cd 01-lab
terraform init
terraform apply -auto-approve

# name<TAB>target group ARN, one line per site, plus the SFTP NLB's.
targets=$( (terraform output -json sites \
    | jq -r 'to_entries[] | "\(.key)\t\(.value.target_group_arn)"';
  terraform output -json sftp | jq -r '"sftp\t\(.target_group_arn)"') )
cd ..

# ==============================================================================
# WAIT FOR THE BACKENDS
# ==============================================================================
#
# A healthy target proves NGINX (or sshd, for SFTP) finished its user data
# and that the load balancer can reach it. The waiter polls for up to 10
# minutes per target group.
# ==============================================================================

while IFS=$'\t' read -r site tg_arn; do
  echo "NOTE: Waiting for ${site}'s backend to pass its health check."
  if ! aws elbv2 wait target-in-service --target-group-arn "${tg_arn}"; then
    echo "ERROR: ${site}'s target group has no healthy target."
    aws elbv2 describe-target-health --target-group-arn "${tg_arn}" \
      --query "TargetHealthDescriptions[].TargetHealth" --output table
    exit 1
  fi
done <<<"${targets}"

# ==============================================================================
# WAIT FOR THE TUNNEL
# ==============================================================================
#
# The connector installs cloudflared at boot and then dials Cloudflare;
# until it has, Cloudflare answers the site with error 1033. Polls the
# tunnel's status for up to 10 minutes.
# ==============================================================================

echo "NOTE: Waiting for the cloudflared connector to bring the tunnel up."

account_id=$(terraform -chdir=01-lab output -raw account_id)
tunnel_id=$(terraform -chdir=01-lab output -raw tunnel_id)
status=unknown
for attempt in $(seq 1 60); do
  status=$(curl -sS --max-time 20 \
    -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/accounts/${account_id}/cfd_tunnel/${tunnel_id}" \
    | jq -r '.result.status // "unknown"')
  [[ "${status}" == "healthy" ]] && break
  sleep 10
done
if [[ "${status}" != "healthy" ]]; then
  echo "ERROR: The tunnel is ${status}. Check the connector over SSM:"
  echo "       /var/log/alb-cft-connector.log, systemctl status cloudflared"
  exit 1
fi
echo "NOTE: Tunnel is healthy."

./validate.sh
