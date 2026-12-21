# aws-alb-cloudflare-tunnel

Zero Trust lab: an app in private AWS subnets published through a **Cloudflare Tunnel**, behind **Cloudflare Access** with an **Amazon Cognito** user pool as a generic OIDC identity provider. No inbound rule from any address range anywhere in the VPC. One Terraform apply (53 resources). Self sign-up on the Cognito hosted UI (added 2026-12-21 at the user's request): a post-confirmation Lambda adds new accounts to `allowed`. Built 2026-12-21, seeded from aws-alb-cloudflare (same backend, cert pattern, PQ policy); that lab's DNS-only/proxied versions stay in their own repo.

## Architecture

```
01-lab (one apply):
  data.cloudflare_zone, data.cloudflare_zero_trust_organization (auth_domain → team_name)
  aws_acm_certificate.lab → cloudflare_dns_record.cert_validation (DNS only) → aws_acm_certificate_validation
  VPC 10.0.1.0/24: public_a (NAT only), private_a (backend), private_b (connector); ALB in private a+b
  SGs: connector (no ingress) → ALB (443 from connector SG) → backend (443 from ALB SG)
  aws_lb.alb internal, :443 PQ policy, ACM cert; TG HTTPS:443; no :80
  cloudflare_zero_trust_tunnel_cloudflared (config_src=cloudflare)
    → data ..._tunnel_cloudflared_token → aws_ssm_parameter SecureString /alb-cft/tunnel-token
    → aws_instance.connector (user data: snap aws-cli, get-parameter → /etc/cloudflared/token.env, apt docker.io + docker-compose-v2,
      /opt/cloudflared/compose.yaml: cloudflare/cloudflared:${var.cloudflared_version} (default 2026.12.2), restart unless-stopped,
      network_mode host, env_file token, --metrics 127.0.0.1:20241)
  ..._tunnel_cloudflared_config: tunnel.<zone> → https://<internal ALB DNS>, origin_server_name=fqdn,
     access {required, team_name, aud_tag=[app.aud]}; catch-all http_status:404
  cloudflare_dns_record.app CNAME → <tunnel>.cfargotunnel.com proxied ttl 1
  Cognito: pool (email username, self sign-up, auto-verify email, COGNITO_DEFAULT sender 50/day, lambda_config.post_confirmation), domain alb-cft-<hex> managed_login_version=1, client (secret, code, callback https://<team>/cdn-cgi/access/callback),
           group allowed, users allowed@<zone> (in group) + denied@<zone>, random passwords, SUPPRESS
  Access: identity_provider type oidc (Cognito URLs, claims [cognito:groups], pkce), policy include oidc claim cognito:groups=allowed,
          application self_hosted domain=fqdn, allowed_idps=[cognito], auto_redirect, session 1h
  signup.tf: Lambda python3.14 alb-cft-post-confirmation (PostConfirmation_ConfirmSignUp only → AdminAddUserToGroup allowed),
             role scoped to userpool/* in the account (pool ARN would be a cycle), aws_lambda_permission source_arn = pool
```

## Layout

```
aws-alb-cloudflare-tunnel/
├── lab.env            # ZONE_NAME (mikes-cloudflare-labs.com) + HOST_NAME (tunnel)
├── 01-lab/            # main, cert, network, backend, alb, tunnel, connector, cognito, signup, access, outputs; code/post_confirmation.py
│   └── scripts/       # backend.sh.tpl (page: user, CF-Ray, proto, backend TLS), connector.sh.tpl
├── apply.sh           # check_env → apply → TG healthy → tunnel healthy (poll API ≤10 min) → validate.sh
├── validate.sh        # 13 checks incl. curl sign-in as both users; prints passwords
├── destroy.sh         # terraform destroy (token needed)
├── check_env.sh       # tools, AWS, token, zone, Zero Trust org (auth_domain), read perms for tunnels/apps/IdPs, delegation
└── make_diagram.py    # architecture-{light,dark}.svg
```

## validate.sh checks

| # | Check |
|---|---|
| 1 | API: CNAME → <tunnel>.cfargotunnel.com, proxied |
| 2 | validation CNAME at the Cloudflare NS = ACM's value |
| 3 | ACM ISSUED |
| 4 | listener default cert = requested cert |
| 5 | ALB Scheme internal |
| 6 | no SG in the VPC has IpRanges/Ipv6Ranges ingress |
| 7 | API cfd_tunnel status healthy, connections > 0 (lists colos) |
| 8 | GET / via edge → 302 https://<team>/cdn-cgi/access/login/... |
| 9 | Access page's Cognito href (JS auto-redirect) followed → https://<cognito>/login |
| 10 | allowed: POST login form (_csrf) → follow → backend page, user cell = email, proto https, backend TLSv1.2/3 |
| 11 | denied: ends on team domain with "That account does not have access" (HTTP 200) |
| 12 | SignUp API (SECRET_HASH) → AdminConfirmSignUp (runs trigger) → in group allowed → curl sign-in reaches page → admin-delete-user (also on EXIT trap) |
| 13 | ML-KEM-only handshake to the edge (SKIP without OpenSSL 3.5) |

## Gotchas

- Cloudflare Email Obfuscation rewrites emails in HTML; the page wraps the user cell in `<!--email_off-->`; validate's `cell()` strips comments.
- Access `auto_redirect_to_identity` is a JS redirect on the Access page (200), not an HTTP 302; validate greps the `href="https://<cognito>/oauth2/authorize..."` and un-escapes `&amp;`.
- Access denial is HTTP 200 on the team domain, text "That account does not have access."
- First connector boot hit "unable to contact snap store" (snapd at early boot); snap install now retried; PATH needs /snap/bin under cloud-init.
- `Cf-Access-Authenticated-User-Email` and `Cf-Access-Jwt-Assertion` do reach NGINX through the tunnel and ALB (verified with a temporary log_format).
- cloudflared `origin_request.access` enforces the Access JWT at the origin; `origin_server_name` makes it verify the ACM cert on the internal ALB's DNS name.
- Team domain was auto-generated: bold-violet-215c.cloudflareaccess.com. It is read from the org data source, never hard-coded.
- Destroy order is implied: connector → SSM parameter → token data → tunnel. destroy.sh not yet run (auto-mode blocks `terraform destroy` unless the user asks).
- Connector converted to Docker Compose 2026-12-21 at the user's request (they expect to run cloudflared in containers); 13/13 after, and survived a reboot (container back, tunnel healthy).
- Verified 2026-12-21: 13/13 after self sign-up (in-place pool update + 5 resources), rerun plan clean. The sign-up check mails a code to signup-test-*@<zone> (no MX), counting toward Cognito's 50/day.

## House rules

Comment the why; comment lines ≤ 80 chars; 80-wide `# ====` / `# ----` headers in .tf/.sh/.py; scripts keep `set -euo pipefail`; Google-style docstrings; no `__pycache__`.
