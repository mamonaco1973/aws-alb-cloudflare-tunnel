#!/bin/bash
# ==============================================================================
# connector.sh.tpl — cloudflared in Docker, run by Docker Compose
#
# Rendered by Terraform (templatefile) and run once by cloud-init.
#
#   1  read the tunnel token from SSM Parameter Store (SecureString)
#   2  install Docker and the Compose plugin from Ubuntu's archive
#   3  write /opt/cloudflared/compose.yaml and start it: one container,
#      cloudflare/cloudflared:${cloudflared_version}, token from a root-only
#      env file
#
# Docker keeps the container running: restart: unless-stopped brings it
# back after a crash, and because the docker service starts at boot, after
# a reboot too. No systemd unit of its own is needed.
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
# Docker and Compose
# ------------------------------------------------------------------------------
# Ubuntu's own packages: docker.io (the engine) and docker-compose-v2 (the
# "docker compose" plugin). No third-party apt repository to add.
# ------------------------------------------------------------------------------

apt-get update -y
apt-get install -y docker.io docker-compose-v2
systemctl enable --now docker

# ------------------------------------------------------------------------------
# compose.yaml
# ------------------------------------------------------------------------------
# image          pinned (Terraform variable cloudflared_version), so a new
#                cloudflared release never arrives unannounced; change the
#                variable to upgrade, which rebuilds this instance.
# command        --no-autoupdate: the image is the version. The metrics
#                server answers /ready with 200 once a connection to
#                Cloudflare is up: curl -s localhost:20241/ready over SSM.
# env_file       TUNNEL_TOKEN from the root-only file, not on the command
#                line or in compose.yaml.
# network_mode   host: cloudflared uses the instance's network and DNS
#                directly (the internal ALB's name resolves through the VPC
#                resolver either way), and the metrics port is on the
#                instance's localhost without publishing it.
# ------------------------------------------------------------------------------

install -d -m 755 /opt/cloudflared
cat > /opt/cloudflared/compose.yaml <<'COMPOSE'
services:
  cloudflared:
    image: cloudflare/cloudflared:${cloudflared_version}
    container_name: cloudflared
    restart: unless-stopped
    network_mode: host
    env_file: /etc/cloudflared/token.env
    command: tunnel --no-autoupdate --metrics 127.0.0.1:20241 run
COMPOSE

# Pull separately so a Docker Hub hiccup at boot is retried, not fatal.
for attempt in $(seq 1 10); do
  docker compose -f /opt/cloudflared/compose.yaml pull && break
  echo "NOTE: Image pull failed (attempt $${attempt}), retrying."
  sleep 10
done

docker compose -f /opt/cloudflared/compose.yaml up -d
docker compose -f /opt/cloudflared/compose.yaml ps
echo "NOTE: Bootstrap complete."
