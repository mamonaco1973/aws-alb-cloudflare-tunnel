#!/bin/bash
# ==============================================================================
# connector.sh.tpl — cloudflared as a systemd service
#
# Rendered by Terraform (templatefile) and run once by cloud-init.
#
#   1  read the tunnel token from SSM Parameter Store (SecureString)
#   2  install cloudflared from Cloudflare's GitHub releases
#   3  run "cloudflared tunnel run" with the token from a root-only file
#
# The tunnel's routing rules are not here: they live at Cloudflare
# (config_src = "cloudflare") and cloudflared downloads them when it
# connects, so a change to them needs no change on this instance.
# ==============================================================================

set -euo pipefail

exec > >(tee -a /var/log/alb-cft-connector.log) 2>&1

export DEBIAN_FRONTEND=noninteractive
# Snaps install their commands in /snap/bin, which cloud-init leaves off
# PATH.
export PATH="$PATH:/snap/bin"

# ------------------------------------------------------------------------------
# The token
# ------------------------------------------------------------------------------
# Ubuntu's AMIs ship snapd (the SSM agent is a snap), and the AWS CLI is a
# snap too. The instance role allows ssm:GetParameter on this one
# parameter only. Retried, because IAM changes can take a few seconds to
# reach a brand-new instance.
# ------------------------------------------------------------------------------

# Retried: during first boot snapd can time out reaching the Snap Store
# ("unable to contact snap store") even though the network works a few
# seconds later.
for attempt in $(seq 1 30); do
  snap install aws-cli --classic && break
  echo "NOTE: Snap Store not reachable yet (attempt $${attempt}), retrying."
  sleep 10
done
command -v aws >/dev/null || { echo "ERROR: aws-cli did not install."; exit 1; }

token=""
for attempt in $(seq 1 30); do
  if token=$(aws ssm get-parameter --region us-east-1 \
      --name "${token_parameter}" --with-decryption \
      --query Parameter.Value --output text); then
    break
  fi
  echo "NOTE: Token not readable yet (attempt $${attempt}), retrying."
  sleep 10
done
if [[ -z "$${token}" ]]; then
  echo "ERROR: Could not read ${token_parameter}."
  exit 1
fi

install -d -m 700 /etc/cloudflared
umask 077
printf 'TUNNEL_TOKEN=%s\n' "$${token}" > /etc/cloudflared/token.env
unset token

# ------------------------------------------------------------------------------
# cloudflared
# ------------------------------------------------------------------------------
# The latest release's .deb from GitHub: one download, no apt repository
# to add, works on any Ubuntu release.
# ------------------------------------------------------------------------------

curl -fsSL -o /tmp/cloudflared.deb \
  https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64.deb
dpkg -i /tmp/cloudflared.deb
cloudflared --version

# ------------------------------------------------------------------------------
# The service
# ------------------------------------------------------------------------------
# TUNNEL_TOKEN from a root-only file instead of --token on the command
# line, where any user could read it with ps. --no-autoupdate leaves
# upgrades to apt/dpkg. The metrics server on localhost answers /ready
# with 200 once at least one connection to Cloudflare is up, which is
# handy over SSM: curl -s localhost:20241/ready
# ------------------------------------------------------------------------------

cat > /etc/systemd/system/cloudflared.service <<'UNIT'
[Unit]
Description=Cloudflare Tunnel connector (alb-cft lab)
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
EnvironmentFile=/etc/cloudflared/token.env
ExecStart=/usr/bin/cloudflared --no-autoupdate --metrics 127.0.0.1:20241 tunnel run
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now cloudflared
echo "NOTE: Bootstrap complete."
