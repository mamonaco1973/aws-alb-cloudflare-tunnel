#!/bin/bash
# ==============================================================================
# backend.sh.tpl — NGINX on HTTPS behind the ALB, long-lived self-signed
#
# Rendered by Terraform (templatefile) and run once by cloud-init. Serves
# one page on port 443 plus /health for the target group.
#
# The request reaches the ALB through a Cloudflare Tunnel:
#
#   browser -> Cloudflare      Cloudflare's edge certificate (browsers
#                              check), then Cloudflare Access sign-in
#   Cloudflare -> cloudflared  the tunnel the connector opened outbound
#   cloudflared -> ALB         the ALB's ACM certificate (cloudflared
#                              checks it against <host>.<zone>)
#   ALB -> here                this server's own self-signed certificate
#
# The last one can be self-signed and long-lived because nobody checks
# it: an ALB encrypts to its targets but does not validate their
# certificates, and no browser ever sees this one. It still encrypts the
# hop inside the VPC. An ACM public certificate could not go here anyway:
# ACM never hands out its private key.
#
# The page shows who Access signed in (Cf-Access-Authenticated-User-Email,
# added by Cloudflare), CF-Ray (the edge request), X-Forwarded-Proto
# (added by the ALB: how cloudflared reached it) and NGINX's own
# $ssl_protocol for the last hop.
# ==============================================================================

set -euo pipefail

exec > >(tee -a /var/log/alb-cft-bootstrap.log) 2>&1

export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y nginx openssl

# ------------------------------------------------------------------------------
# The backend's own certificate: self-signed, ten years
# ------------------------------------------------------------------------------
# Ten years so that nothing ever has to renew it for the life of the
# instance. The name in it does not matter: the ALB does not check it.
# ------------------------------------------------------------------------------

mkdir -p /etc/nginx/ssl
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -subj "/CN=alb-cft-${site}-backend/O=alb-cft lab (self-signed backend)" \
  -keyout /etc/nginx/ssl/backend.key -out /etc/nginx/ssl/backend.crt
chmod 600 /etc/nginx/ssl/backend.key

# ------------------------------------------------------------------------------
# Instance identity, for the page
# ------------------------------------------------------------------------------
# IMDSv2 only (the instance requires tokens).
# ------------------------------------------------------------------------------

token=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" \
  -H "X-aws-ec2-metadata-token-ttl-seconds: 300")
imds() {
  curl -s -H "X-aws-ec2-metadata-token: $${token}" \
    "http://169.254.169.254/latest/meta-data/$1"
}
instance_id=$(imds instance-id)
private_ip=$(imds local-ipv4)
az=$(imds placement/availability-zone)

# ------------------------------------------------------------------------------
# The page
# ------------------------------------------------------------------------------
# @USER@, @CF_RAY@, @PROTO@ and @BACKEND_TLS@ are filled in per request by
# sub_filter below. The email_off comments stop Cloudflare's Email
# Obfuscation (on by default) from replacing the signed-in address with
# "[email protected]" and a script; Cloudflare removes the comments.
# ------------------------------------------------------------------------------

cat > /var/www/html/index.html <<HTML
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>alb-cft ${site}</title>
<style>
  body { margin: 0; min-height: 100vh; display: flex; align-items: flex-start;
         justify-content: center; background: #0d1117; color: #e6edf3;
         font-family: -apple-system, "Segoe UI", Helvetica, Arial,
         sans-serif; }
  /* Everything is sized in vw, so the page fills the window at any size
     and the host name stays on one line (the page is shown on video). */
  main { width: 92vw; padding: 3vw 0; }
  h1 { font-size: max(24px, 4.4vw); margin: 0 0 1vw; white-space: nowrap; }
  .lock { color: ${accent}; }
  p { font-size: max(15px, 1.6vw); color: #8b949e; line-height: 1.5; }
  .flow { font-size: max(16px, 1.9vw); margin: 2vw 0; color: #e6edf3; }
  .flow b { color: ${accent}; }
  table { border-collapse: collapse; font-size: max(15px, 1.5vw); }
  td { padding: 6px 32px 6px 0; }
  td:first-child { color: #8b949e; }
</style>
</head>
<body>
<main>
  <h1><span class="lock">&#128274;</span> ${fqdn}</h1>
  <p>Signed in by Cloudflare Access through Amazon Cognito, then carried
     down a Cloudflare Tunnel to an internal Application Load Balancer.
     Nothing in this VPC accepts connections from the internet: the
     tunnel connector dialed out to Cloudflare.</p>
  <div class="flow">Browser <b>&mdash;HTTPS&rarr;</b> Cloudflare Access
     <b>&mdash;tunnel&rarr;</b> cloudflared <b>&mdash;HTTPS (ACM)&rarr;</b>
     internal ALB <b>&mdash;HTTPS (self-signed)&rarr;</b> this server</div>
  <table>
    <tr><td>Site (one of several on the same tunnel)</td><td id="site">${site}</td></tr>
    <tr><td>Signed in as</td><td id="user"><!--email_off-->@USER@<!--/email_off--></td></tr>
    <tr><td>Cloudflare request (CF-Ray)</td><td id="cf_ray">@CF_RAY@</td></tr>
    <tr><td>cloudflared reached the ALB over</td><td id="proto">@PROTO@</td></tr>
    <tr><td>The ALB reached this server over</td>
        <td id="backend_tls">@BACKEND_TLS@</td></tr>
    <tr><td>Backend instance</td><td>$${instance_id}</td></tr>
    <tr><td>Private IP</td><td>$${private_ip}</td></tr>
    <tr><td>Availability Zone</td><td>$${az}</td></tr>
  </table>
</main>
</body>
</html>
HTML

# ------------------------------------------------------------------------------
# /healthz: public, no sign-in
# ------------------------------------------------------------------------------
# Answered by this server, through the ALB and the tunnel, to anyone:
# Cloudflare Access has a Bypass application for exactly this path
# (access.tf), and the tunnel routes it without the Access token check
# (tunnel.tf). It names the site and the instance so a monitor can tell
# which backend answered, and says nothing about the visitor.
#
# /health (no z) is the ALB target group's own check; it never leaves the
# VPC.
# ------------------------------------------------------------------------------

cat > /var/www/html/healthz.json <<JSON
{"status":"ok","site":"${site}","instance":"$${instance_id}","az":"$${az}"}
JSON

cat > /etc/nginx/sites-available/default <<'NGINX'
server {
    listen 443 ssl default_server;
    ssl_certificate     /etc/nginx/ssl/backend.crt;
    ssl_certificate_key /etc/nginx/ssl/backend.key;
    ssl_protocols       TLSv1.2 TLSv1.3;

    root /var/www/html;
    index index.html;

    location = /health {
        access_log off;
        return 200 "ok\n";
    }

    location = /healthz {
        default_type application/json;
        add_header Cache-Control "no-store" always;
        try_files /healthz.json =404;
    }

    location / {
        sub_filter_once on;
        sub_filter '@USER@' '$http_cf_access_authenticated_user_email';
        sub_filter '@CF_RAY@' '$http_cf_ray';
        sub_filter '@PROTO@' '$http_x_forwarded_proto';
        sub_filter '@BACKEND_TLS@' '$ssl_protocol';
        try_files $uri $uri/ =404;
    }
}
NGINX

systemctl enable nginx
systemctl restart nginx
echo "NOTE: Bootstrap complete."
