#!/bin/bash
# ==============================================================================
# destroy.sh — tear down the Cloudflare Tunnel + Access + Cognito lab
#
# One terraform destroy removes everything the lab made, in AWS and at
# Cloudflare:
#
#   AWS         the VPC, NAT gateway, internal ALB, backend, connector,
#               the ACM certificate, the SSM parameter, the Cognito pool
#               and its users
#   Cloudflare  the tunnel, its route and CNAME, the Access application,
#               policy and Cognito identity provider, and ACM's
#               validation CNAME
#
# The validation record has to go too: ACM gives the same validation
# CNAME to every certificate this account requests for the same name, so
# a leftover record would make the next apply fail creating it.
#
# The Cloudflare zone, its other records and the Zero Trust organization
# are never touched. Safe to rerun.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

export AWS_DEFAULT_REGION="us-east-1"
# AWS_REGION, if set in the caller's shell, overrides AWS_DEFAULT_REGION.
export AWS_REGION="us-east-1"

# Same names apply.sh used.
source ./lab.env

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
  echo "ERROR: CLOUDFLARE_API_TOKEN is not set; Terraform needs it to"
  echo "       delete the tunnel, the Access setup and the records."
  exit 1
fi

cd 01-lab
terraform init

if [[ -n "$(terraform state list 2>/dev/null)" ]]; then
  echo "NOTE: Destroying the lab in AWS and at Cloudflare."
  # Cloudflare keeps the connector's connections open for a minute or two
  # after the instance is gone, and refuses to delete the tunnel until
  # they close (error 1022). Everything else is gone by then, so waiting
  # and running destroy again finishes the job.
  for attempt in 1 2 3 4; do
    if terraform destroy -auto-approve; then
      break
    fi
    if [[ "${attempt}" -eq 4 ]]; then
      echo "ERROR: terraform destroy failed four times; rerun destroy.sh."
      exit 1
    fi
    echo "NOTE: Retrying in 60s (the tunnel may still show connections)."
    sleep 60
  done
else
  echo "NOTE: 01-lab has nothing deployed."
fi

echo "NOTE: Teardown complete."
