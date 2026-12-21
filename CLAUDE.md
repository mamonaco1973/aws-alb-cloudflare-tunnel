# aws-alb-cloudflare-tunnel

Zero Trust lab: two sites (site1/site2.<zone>, `var.sites`) in private AWS subnets published through ONE **Cloudflare Tunnel**, behind **Cloudflare Access** with an **Amazon Cognito** user pool as a generic OIDC identity provider. No inbound rule from any address range anywhere in the VPC. One Terraform apply (78 resources). SFTP added 2026-12-21: sftp.<zone> → tunnel route ssh://<internal NLB>:22 → Ubuntu sshd, one chrooted key-only user; Access app with service token (Service Auth) + Cognito allowed group; client uses `cloudflared access ssh` ProxyCommand (cloudflared 2026.12.2 installed at ~/.local/bin with the user's OK). NAT-IP exception added 2026-12-21: policy from_vpc decision non_identity (Service Auth) include ip <NAT EIP>/32, precedence 1 on each site app. Public `/healthz` exception added 2026-12-21 (Access Bypass app per site + tunnel route `^/healthz$` without the token check + NGINX JSON). Converted from one site (tunnel.<zone>) to two on 2026-12-21 at the user's request (option A: both sites use the allowed group). Self sign-up on the Cognito hosted UI (added 2026-12-21 at the user's request): a post-confirmation Lambda adds new accounts to `allowed`. Built 2026-12-21, seeded from aws-alb-cloudflare (same backend, cert pattern, PQ policy); that lab's DNS-only/proxied versions stay in their own repo.

## Architecture

```
01-lab (one apply):
  data.cloudflare_zone, data.cloudflare_zero_trust_organization (auth_domain → team_name)
  local.sites = { for i, name in var.sites : name => {fqdn, subnet (alternating private_a/b), accent colour} }
  per site (for_each local.sites): aws_acm_certificate.lab → cloudflare_dns_record.cert_validation (DNS only) → aws_acm_certificate_validation
  VPC 10.0.1.0/24: public_a (NAT only), private_a/b (backends alternate, connector in b); each ALB in private a+b
  SGs: connector (no ingress) → ALB (443 from connector SG) → backend (443 from ALB SG)
  per site: aws_lb.alb[site] alb-cft-<site> internal, :443 PQ policy, its ACM cert; TG alb-cft-<site>-web; backend alb-cft-<site>-backend; no :80
  cloudflare_zero_trust_tunnel_cloudflared (config_src=cloudflare)
    → data ..._tunnel_cloudflared_token → aws_ssm_parameter SecureString /alb-cft/tunnel-token
    → aws_instance.connector (user data: snap aws-cli, get-parameter → /etc/cloudflared/token.env, apt docker.io + docker-compose-v2,
      /opt/cloudflared/compose.yaml: cloudflare/cloudflared:${var.cloudflared_version} (default 2026.12.2), restart unless-stopped,
      network_mode host, env_file token, --metrics 127.0.0.1:20241)
  ..._tunnel_cloudflared_config: ingress = concat(flatten([for site: [
       {<site>.<zone>, path "^/healthz$" → https://<site ALB DNS>, origin_server_name only (NO access check)},
       {<site>.<zone> → https://<site ALB DNS>, origin_server_name, access {required, team_name, aud_tag=[app[site].aud]}}]]),
     [catch-all http_status:404])
  cloudflare_dns_record.app[site] CNAME → <tunnel>.cfargotunnel.com proxied ttl 1 (all sites → same tunnel)
  Cognito: pool (email username, self sign-up, auto-verify email, COGNITO_DEFAULT sender 50/day, lambda_config.post_confirmation), domain alb-cft-<hex> managed_login_version=1, client (secret, code, callback https://<team>/cdn-cgi/access/callback),
           group allowed, users allowed@<zone> (in group) + denied@<zone>, random passwords, SUPPRESS
  Access: identity_provider type oidc (Cognito URLs, claims [cognito:groups], pkce), policy include oidc claim cognito:groups=allowed,
          application[site] self_hosted domain=fqdn (shared policy),
          policy "from_vpc" decision non_identity include ip NAT EIP/32 (precedence 1, before allowed_group);
          policy "public" decision bypass include everyone; application healthz[site] domain="<fqdn>/healthz" (most specific wins), allowed_idps=[cognito], auto_redirect, session 1h
  signup.tf: Lambda python3.14 alb-cft-post-confirmation (PostConfirmation_ConfirmSignUp only → AdminAddUserToGroup allowed),
             role scoped to userpool/* in the account (pool ARN would be a cycle), aws_lambda_permission source_arn = pool
```

## Layout

```
aws-alb-cloudflare-tunnel/
├── lab.env            # ZONE_NAME (mikes-cloudflare-labs.com); sites list is var.sites in main.tf
├── 01-lab/            # main, cert, network, backend, alb, tunnel, connector, cognito, signup, access, outputs; code/post_confirmation.py
│   └── scripts/       # backend.sh.tpl (title "alb-cft <site>", accent colour; page: site, user, CF-Ray, proto, backend TLS), connector.sh.tpl
├── apply.sh           # check_env → apply → each site's TG healthy → tunnel healthy (poll API ≤10 min) → validate.sh
├── validate.sh        # 22 checks with 2 sites (4 per site + 10 shared + 4 SFTP); numbering is dynamic
├── keys/              # sftpuser key pair from apply.sh (ssh-keygen ed25519); git-ignored; only .pub read by Terraform incl. curl sign-in as both users; prints passwords
├── destroy.sh         # terraform destroy (token needed)
├── check_env.sh       # tools, AWS, token, zone, Zero Trust org (auth_domain), read perms for tunnels/apps/IdPs, delegation
└── make_diagram.py    # architecture-{light,dark}.svg
```

## validate.sh checks

Per site (from the `sites` output map): record (API CNAME → tunnel, proxied, edge IP), certificate (validation CNAME at the Cloudflare NS = ACM value, ISSUED, listener default cert), ALB (Scheme internal), /healthz (no cookies → 200 JSON with .site == site; /healthz/x != 200, actually 403).
Shared: No inbound (no SG IpRanges/Ipv6Ranges), Tunnel (status healthy + `/cfd_tunnel/<id>/configurations` ingress hostnames, `unique`, == all sites), Access gate (every site 302 → team login), Login page (Access page's Cognito href followed → /login), allowed -> site1 (curl sign-in, page title `alb-cft site1`, user cell), allowed -> site2.. (same jar, `to_login` must NOT stop at Cognito /login → single sign-on), denied (team domain, "That account does not have access"), Self sign-up (SignUp + SECRET_HASH → AdminConfirmSignUp → in allowed → sign-in → delete, EXIT trap), Key exchange.

## Gotchas

- Cloudflare Email Obfuscation rewrites emails in HTML; the page wraps the user cell in `<!--email_off-->`; validate's `cell()` strips comments.
- Access `auto_redirect_to_identity` is a JS redirect on the Access page (200), not an HTTP 302; validate greps the `href="https://<cognito>/oauth2/authorize..."` and un-escapes `&amp;`.
- Access denial is HTTP 200 on the team domain, text "That account does not have access."
- First connector boot hit "unable to contact snap store" (snapd at early boot); snap install now retried; PATH needs /snap/bin under cloud-init.
- `Cf-Access-Authenticated-User-Email` and `Cf-Access-Jwt-Assertion` do reach NGINX through the tunnel and ALB (verified with a temporary log_format).
- cloudflared `origin_request.access` enforces the Access JWT at the origin; `origin_server_name` makes it verify the ACM cert on the internal ALB's DNS name.
- Team domain was auto-generated: bold-violet-215c.cloudflareaccess.com. It is read from the org data source, never hard-coded.
- Destroy order is implied: connector → SSM parameter → token data → tunnel. First real destroy (2026-12-21) failed at the very end: Cloudflare 1022 "tunnel has active connections" right after the connector was terminated; a rerun a minute later deleted it. destroy.sh now retries terraform destroy up to 4 times, 60s apart.
- Connector converted to Docker Compose 2026-12-21 at the user's request (they expect to run cloudflared in containers); 13/13 after, and survived a reboot (container back, tunnel healthy).
- SFTP: sftp.tf (NLB internal with SG: 22 from connector SG; server SG 22 from NLB SG; target TCP health check), scripts/sftp.sh.tpl (useradd nologin, /sftp/<u> root 755 chroot, upload/ owned by user, AuthorizedKeysFile /etc/ssh/authorized_keys/%u, ForceCommand internal-sftp -d /upload, AllowUsers, no forwarding/TTY; drop-in 10-*.conf so first value wins). Public key via file() with fileexists() fallback + precondition; private key never in state (verified 0 matches). validate passes the service token via TUNNEL_SERVICE_TOKEN_ID/SECRET env, own known_hosts with accept-new. 22/22 first apply (11 added).
- Service Auth (non_identity) on an IP-only rule DOES issue the app JWT (verified: curl from a backend via NAT → 200 through cloudflared's access check); Bypass would 403 on the main routes. validate "From the VPC" runs curl over SSM (aws ssm wait command-executed) on the first site's backend. 18/18.
- Run terraform plan only after `source lab.env` (and with -input=false): without TF_VAR_zone_name it waits at a prompt.
- Bypass gives no Cf-Access-Jwt-Assertion, so a bypassed path needs its own tunnel route without `access`; Access path apps match prefixes, the tunnel `path` regex is exact, so /healthz/x → 403 (cloudflared token check). 17/17, plan clean.
- One→two sites on the live lab: backed up state, `terraform state mv` of the single resources to `["site1"]` (no moved blocks committed), one apply 18 add / 3 change / 8 destroy, 15/15, rerun clean. Old tunnel.<zone> records gone.
- Verified 2026-12-21: 13/13 after self sign-up (in-place pool update + 5 resources), rerun plan clean. The sign-up check mails a code to signup-test-*@<zone> (no MX), counting toward Cognito's 50/day.

## House rules

Comment the why; comment lines ≤ 80 chars; 80-wide `# ====` / `# ----` headers in .tf/.sh/.py; scripts keep `set -euo pipefail`; Google-style docstrings; no `__pycache__`.
