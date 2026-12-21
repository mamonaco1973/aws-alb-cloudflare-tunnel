# Zero Trust for an AWS App — Cloudflare Tunnel, Cloudflare Access and Amazon Cognito

This lab publishes a web app that runs in private AWS subnets **without
opening a single inbound port**. A small `cloudflared` connector inside the
VPC dials *out* to Cloudflare and holds a **Cloudflare Tunnel** open.
Cloudflare sends requests for the app's name back down that tunnel, but
only after **Cloudflare Access** has signed the visitor in. The sign-in is
an **Amazon Cognito** user pool, plugged into Access as an OpenID Connect
identity provider, and only members of one Cognito group get through.
**You can create your own account** on the Cognito sign-in page: confirm
your email and a Cognito trigger adds you to that group.

One `./apply.sh` builds all of it, with no console steps:

* **An ACM certificate** for `tunnel.<your zone>`, validated through a
  DNS-only CNAME that Terraform writes into the Cloudflare zone.
* **A VPC with nothing listening on the internet:** an **internal** ALB
  with the ACM certificate and AWS's post-quantum TLS policy, an NGINX
  backend on HTTPS with its own self-signed certificate, and the
  `cloudflared` connector. They are all in private subnets, and the NAT
  gateway is their only way out.
* **A Cognito user pool** with its hosted login page and **self sign-up**,
  an app client for Access, a group named `allowed`, a post-confirmation
  Lambda that adds every new account to that group, and two lab users: one
  in the group and one not.
* **Cloudflare Access**, with Cognito as the identity provider, an
  application on `tunnel.<your zone>` and a policy that admits the
  `allowed` group.
* **The Cloudflare Tunnel**, its route to the internal ALB, a proxied
  CNAME to it, and the tunnel token in SSM Parameter Store for the
  connector.

`./apply.sh` then runs **`./validate.sh`**, which checks all of it and
signs in through the real browser flow as both users. The one in the group
gets the page; the other is turned away. It also signs up a throwaway
account, checks that it gets in, and deletes it. `./destroy.sh` removes
everything.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="architecture-dark.svg">
  <img alt="terraform apply creates a Cloudflare Tunnel, a Cloudflare Access application with a Cognito user pool as its OIDC sign-in, and the DNS records. A browser connects over HTTPS to Cloudflare Access, signs in at the Cognito hosted login, and only members of the Cognito group allowed get through. Cloudflare sends the request down the tunnel, which the cloudflared connector in a private subnet dialed out through the NAT gateway; the connector checks the ACM certificate of the internal ALB, which forwards over HTTPS to an NGINX backend with a ten-year self-signed certificate. Nothing in the VPC accepts inbound connections from the internet." src="architecture-light.svg">
</picture>

Regenerate the diagrams with `python make_diagram.py`.

## How it fits together

### What a visitor goes through

1. **`https://tunnel.<zone>/`** resolves to Cloudflare's edge. The record
   is a proxied CNAME to `<tunnel-id>.cfargotunnel.com`, a name that only
   exists inside Cloudflare.
2. **Access** sees no session and redirects to its sign-in page on your
   team domain, `<team>.cloudflareaccess.com`. Cognito is the only
   identity provider for the app, so that page goes straight on to
   Cognito's hosted login.
3. **Cognito** checks the email and password, then sends the browser back
   to `https://<team>.cloudflareaccess.com/cdn-cgi/access/callback` with
   an authorization code.
4. **Access** exchanges the code (plus the client secret and a PKCE
   verifier) for Cognito's ID token, reads `email` and `cognito:groups`
   from it, and evaluates the policy. `allowed@<zone>` is in the
   `allowed` group, so Access sets its `CF_Authorization` session cookie
   on `tunnel.<zone>` and sends the browser back. `denied@<zone>` signs
   in just as successfully and is shown "That account does not have
   access."
5. **Cloudflare** forwards the request down the tunnel, adding
   `Cf-Access-Jwt-Assertion` (a signed token for this app) and
   `Cf-Access-Authenticated-User-Email`.
6. **`cloudflared`** checks that token itself, then connects to the
   internal ALB over HTTPS and checks the ALB's ACM certificate against
   `tunnel.<zone>`.
7. **The ALB** forwards to NGINX over HTTPS. The page shows who signed in,
   the `CF-Ray`, and the TLS version of each hop.

### Why nothing is open

| Security group | Inbound |
|---|---|
| connector | **none**; `cloudflared` only dials out (to Cloudflare on 7844, QUIC or HTTP/2) |
| internal ALB | 443 from the connector's security group |
| backend | 443 from the ALB's security group |

No rule names an address range, not even Cloudflare's. `validate.sh`
check 6 proves it across the whole VPC. Compare that with putting the
Cloudflare proxy in front of a *public* ALB, where the ALB still has to
accept Cloudflare's IP ranges, and anyone who also proxies through
Cloudflare could reach it. Here the only path in is the tunnel, and the
tunnel only carries requests that Access signed for this app.

### Two checks at the origin, not just the edge

The tunnel's route, in `tunnel.tf`, does two things beyond forwarding:

```hcl
origin_request = {
  origin_server_name = local.fqdn          # SNI + certificate name check
  access = {
    required  = true                       # refuse requests without a valid
    team_name = local.team_name            # Access token for this app
    aud_tag   = [cloudflare_zero_trust_access_application.lab.aud]
  }
}
```

* **The ACM certificate still matters.** The connector reaches the ALB by
  its internal DNS name, which isn't on the certificate, so it asks for
  `tunnel.<zone>` instead and verifies the certificate against that. TLS
  verification stays on: a wrong or expired certificate is refused.
* **`cloudflared` verifies the Access token** on every request, against
  your team's signing keys and this application's audience tag. Even a
  misconfigured Access policy at the edge couldn't deliver an unsigned
  request to the ALB.

### Creating your own account

1. Open `https://tunnel.<zone>/` in a private window. Access sends you to
   the Cognito sign-in page.
2. Click **Sign up**, enter your email address and a password (at least 12
   characters, with upper case, lower case and a number).
3. Cognito emails a six-digit code from **`no-reply@verificationemail.com`**
   (check spam). Enter it on the next page.
4. Confirming the code runs the **post-confirmation trigger**
   (`signup.tf`), a small Lambda that adds the new account to the
   `allowed` group.
5. You're sent back through Access, which reads `cognito:groups` from your
   ID token, finds `allowed`, and lets you in. The page shows your email.

Cognito sends that mail with its own built-in sender: no SES setup, but at
most **50 emails a day** per account. That's fine for a lab; production
would send through SES. To make sign-ups wait for approval instead, remove
`lambda_config` from the user pool: new accounts can then sign in to
Cognito but Access refuses them until someone adds them to `allowed` in
the Cognito console. Anyone who finds the URL can sign up, so destroy the
lab when you're done with it.

### Cognito as an OIDC identity provider

A Cognito user pool is a standard OpenID Connect provider. Access needs
the app client's ID and secret plus three URLs:

| Setting | Value |
|---|---|
| Auth URL | `https://<domain>.auth.us-east-1.amazoncognito.com/oauth2/authorize` |
| Token URL | `https://<domain>.auth.us-east-1.amazoncognito.com/oauth2/token` |
| Certificate URL | `https://cognito-idp.us-east-1.amazonaws.com/<pool-id>/.well-known/jwks.json` |
| Scopes | `openid email profile` |
| Claims | `cognito:groups` (so the policy can match on it) |

The Cognito app client is **confidential** (it has a secret, because Access
exchanges the code server to server), allows only the authorization-code
flow, and has one callback URL:
`https://<team>.cloudflareaccess.com/cdn-cgi/access/callback`.

The Access **policy** doesn't stop at "signed in through Cognito". It
requires the OIDC claim `cognito:groups` to contain `allowed`, which is why
the second lab user is refused even though Cognito accepts their password.
To let a user in, add them to the group in Cognito; Access picks it up at
their next sign-in.

The two Terraform lab users are created with permanent random passwords,
and their email is marked verified, so Cognito sends them no mail. They
never go through sign-up confirmation, so the trigger doesn't touch them:
`denied@<zone>` stays outside the group. The hosted login is the **classic** hosted UI
(`managed_login_version = 1`), a plain HTML form; the newer managed login
works the same way in a browser.

### The tunnel token

`cloudflared` starts with a **tunnel token**: the account, the tunnel ID
and the tunnel secret in one string. Anyone holding it can run a connector
for the tunnel. So the token goes from Terraform into an **SSM Parameter
Store SecureString**, and the connector's role may read only that
parameter. User data would have been simpler, but anyone with
`ec2:DescribeInstanceAttribute` can read user data. On the instance it
lives in a root-only file that Docker Compose passes to the container as
`TUNNEL_TOKEN` (`env_file`), so it's not on the command line or in
`compose.yaml` either. It is still in Terraform state, like every
secret Terraform creates, so keep the state private.

The tunnel's routing lives at Cloudflare (`config_src = "cloudflare"`), so
`cloudflared` needs no config file: it downloads the routes when it
connects, and changing them needs nothing on the instance.

### The connector: `cloudflared` in Docker Compose

The connector instance runs `cloudflared` as a container, the way it would
run on ECS, Kubernetes or any host that already runs containers. At boot
it installs Ubuntu's `docker.io` and `docker-compose-v2` packages and
writes `/opt/cloudflared/compose.yaml`:

```yaml
services:
  cloudflared:
    image: cloudflare/cloudflared:2026.12.2
    container_name: cloudflared
    restart: unless-stopped
    network_mode: host
    env_file: /etc/cloudflared/token.env
    command: tunnel --no-autoupdate --metrics 127.0.0.1:20241 run
```

* **The image is pinned** by the Terraform variable `cloudflared_version`,
  so a new release never shows up unannounced. Change the variable to
  upgrade; the connector instance is rebuilt with the new version.
* **`restart: unless-stopped`** brings the container back after a crash
  and, because the Docker service starts at boot, after a reboot.
* **`network_mode: host`** lets `cloudflared` use the instance's network
  and the VPC's DNS directly, and keeps the metrics port on the instance's
  own `localhost`.

Useful over SSM Session Manager:

```bash
sudo docker compose -f /opt/cloudflared/compose.yaml ps
sudo docker logs cloudflared              # "Registered tunnel connection" x4
curl -s localhost:20241/ready             # 200 once connected
sudo docker compose -f /opt/cloudflared/compose.yaml restart
```

For high availability, run the same compose file on a second instance in
the other private subnet: both use the same token and join the same
tunnel, and Cloudflare spreads requests across them.

### Post-quantum TLS

Cloudflare's edge negotiates hybrid **`X25519MLKEM768`** with current
browsers (`validate.sh` check 12 proves it). The internal ALB uses
`ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09`, and `cloudflared`, a Go
program, offers ML-KEM by default, so the connector-to-ALB hop can be
post-quantum too.

## Prerequisites

* [An AWS Account](https://aws.amazon.com/console/)
* A **domain whose DNS is hosted at Cloudflare** (an active zone). This lab
  uses `mikes-cloudflare-labs.com`; set `ZONE_NAME` in `lab.env` to use
  your own. `HOST_NAME` (default `tunnel`) is the label in front of it.
* **Cloudflare Zero Trust set up** on the account, once, in the dashboard:
  **Zero Trust**, pick a team name, choose the **Free** plan (up to 50
  users). The team name becomes `<team>.cloudflareaccess.com`.
* A **Cloudflare API token**, exported as `CLOUDFLARE_API_TOKEN`, with:

  | Scope | Permission | Level |
  |---|---|---|
  | Zone (your zone) | DNS | Edit |
  | Account | Cloudflare Tunnel | Edit |
  | Account | Access: Apps and Policies | Edit |
  | Account | Access: Organizations, Identity Providers, and Groups | Edit |

* [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
* [Terraform](https://developer.hashicorp.com/terraform/install)
* `jq`, `dig`, `curl` and `openssl` in PATH (OpenSSL 3.5 or later for the
  post-quantum check; older versions skip it)

`check_env.sh` checks the token, the zone, the Zero Trust organization and
the account permissions (by reading) before anything is built.

## Download

```bash
git clone https://github.com/mamonaco1973/aws-alb-cloudflare-tunnel.git
cd aws-alb-cloudflare-tunnel
```

## Deploy

```bash
export CLOUDFLARE_API_TOKEN=...
./apply.sh
```

`apply.sh`:
1. `check_env.sh`: tools, AWS credentials, the token, the zone and its
   delegation, the Zero Trust team domain and the account permissions.
2. `terraform apply` in `01-lab/` (53 resources).
3. Waits for the ALB's health check to report the backend healthy.
4. Waits for Cloudflare to report the tunnel **healthy**, meaning the
   connector has booted, read its token and dialed out.
5. Runs `validate.sh`, which ends by printing both users' passwords.

## Validate

```bash
./validate.sh
```

```
============================================================
Cloudflare Tunnel + Access + Cognito Lab - Validation Output
============================================================

NOTE: Site:         https://tunnel.mikes-cloudflare-labs.com/
NOTE: Team domain:  bold-violet-215c.cloudflareaccess.com
NOTE: Login page:   https://alb-cft-133671.auth.us-east-1.amazoncognito.com/
NOTE: Tunnel:       84fdb892-50d4-4139-a911-df3c3b97a6e5
NOTE: ALB:          internal-alb-cft-975047437.us-east-1.elb.amazonaws.com
NOTE: Certificate:  313e96af-4e9f-43ac-84d1-040d13b57ba0

#  Check               Result                                             Status
-- ------------------  -------------------------------------------------  ------
1  Site record         proxied CNAME -> 84fdb892....cfargotunnel.com      PASS
2  Validation CNAME    DNS only, matches what ACM expects                 PASS
3  ACM status          ISSUED                                             PASS
4  Listener cert       ACM certificate 313e96af...                        PASS
5  Internal ALB        internal: private addresses only                   PASS
6  No inbound          no ingress from any address range                  PASS
7  Tunnel              healthy, 4 connections (iad02,iad03,iad23,iad24)   PASS
8  Access gate         302 to bold-violet-215c.../cdn-cgi/access/login    PASS
9  Login page          Cognito hosted login (alb-cft-133671)              PASS
10 allowed user        backend page as allowed, ALB->backend TLSv1.3      PASS
11 denied user         signed in, Access: no access (not in group)        PASS
12 Self sign-up        new account in allowed, reached the page           PASS
13 Key exchange        X25519MLKEM768 at the edge                         PASS

NOTE: Create your own account at https://tunnel.mikes-cloudflare-labs.com/ (Sign up on the
NOTE: Cognito page; the code comes from no-reply@verificationemail.com),
NOTE: or sign in with:
NOTE:   allowed@mikes-cloudflare-labs.com  <password>  (allowed)
NOTE:   denied@mikes-cloudflare-labs.com   <password>  (denied)

NOTE: All checks passed. https://tunnel.mikes-cloudflare-labs.com/ is reachable only through
NOTE: Cloudflare Access (Cognito sign-in) and the tunnel.
```

| # | Check | What it proves |
|---|---|---|
| 1 | Site record | `tunnel.<zone>` is a proxied CNAME to the tunnel |
| 2 | Validation CNAME | the validation record is DNS only, with the value ACM expects (needed for renewals) |
| 3 | ACM status | the certificate is `ISSUED` |
| 4 | Listener cert | the ALB's `:443` uses it |
| 5 | Internal ALB | the ALB's scheme is `internal` |
| 6 | No inbound | no security group in the VPC admits any address range |
| 7 | Tunnel | Cloudflare reports the tunnel healthy, with the connector's connections and the data centers they reach |
| 8 | Access gate | without a session, the site redirects to the Access sign-in |
| 9 | Login page | Access hands the browser to the Cognito hosted login |
| 10 | allowed user | the full sign-in (Access, Cognito form, callback) ends on the backend page, which names the user and shows the HTTPS hops |
| 11 | denied user | the same sign-in ends at Access's "That account does not have access." |
| 12 | Self sign-up | an account created through Cognito's sign-up API and confirmed is added to `allowed` by the trigger and reaches the page; it's deleted afterwards |
| 13 | Key exchange | an ML-KEM-only client negotiates `X25519MLKEM768` with the edge |

Checks 9–12 drive the browser flow with `curl`. Access's sign-in page
forwards to Cognito with JavaScript, so `validate.sh` takes the same
Cognito link from the page, as a browser would.

## Teardown

```bash
./destroy.sh
```

One `terraform destroy` removes everything the lab made, in AWS and at
Cloudflare: the VPC and everything in it, the ACM certificate, the SSM
parameter, the Cognito pool and every account in it (including ones you
signed up), the post-confirmation Lambda, the tunnel and its route, the
Access application, policy and identity provider, and both DNS records.
The zone, its other records and the Zero Trust organization are never
touched. `CLOUDFLARE_API_TOKEN` must still be set.

## Cost

Per hour while the lab is up, in us-east-1:

* an internal ALB (about $0.0225 an hour, plus a small capacity-unit charge)
* a NAT gateway ($0.045 an hour plus $0.045 per GB through it)
* two `t3.micro` instances (about $0.0104 an hour each) with 8 GiB volumes
* a public IPv4 address for the NAT gateway ($0.005 an hour)

That is roughly **$0.10 an hour**. The ACM certificate, the SSM parameter
(standard tier), the Lambda and Cognito (well within its free tier of
monthly active users) cost nothing here. Cloudflare Tunnel and Access are free on the Zero
Trust Free plan, up to 50 users.

## Files

| Path | Purpose |
|------|---------|
| `lab.env` | `ZONE_NAME` and `HOST_NAME`, sourced by the scripts and passed to Terraform |
| `01-lab/main.tf` | Providers (AWS, Cloudflare, random), inputs, zone and Zero Trust organization lookups |
| `01-lab/cert.tf` | The ACM certificate, its DNS-only validation record at Cloudflare, the wait for `ISSUED` |
| `01-lab/network.tf` | VPC, one public and two private subnets, NAT gateway, security groups (no inbound from any address) |
| `01-lab/backend.tf` | Backend role (SSM only) and the private Ubuntu 26.04 NGINX instance |
| `01-lab/alb.tf` | Internal ALB, target group, `:443` listener (post-quantum policy) |
| `01-lab/tunnel.tf` | The tunnel, its token, its route to the ALB (certificate and Access token checks) and the proxied CNAME |
| `01-lab/connector.tf` | The token in SSM Parameter Store, the connector role and instance |
| `01-lab/cognito.tf` | User pool with self sign-up, hosted login domain, app client for Access, the `allowed` group, two lab users |
| `01-lab/signup.tf` | The post-confirmation Lambda that adds new accounts to `allowed`, its role and Cognito's permission to call it |
| `01-lab/code/post_confirmation.py` | The trigger's code |
| `01-lab/access.tf` | Cognito as an OIDC identity provider, the group policy, the Access application |
| `01-lab/outputs.tf` | Values for the scripts; the lab users' passwords and the app client secret (sensitive) |
| `01-lab/scripts/connector.sh.tpl` | Connector boot: the token from SSM, Docker and Compose, `compose.yaml` running the pinned `cloudflared` image |
| `01-lab/scripts/backend.sh.tpl` | The backend's ten-year self-signed certificate, NGINX on 443, and the demo page |
| `check_env.sh` | Tools, AWS login, the Cloudflare token, zone, Zero Trust organization and permissions |
| `apply.sh` / `validate.sh` / `destroy.sh` | Lab lifecycle |
| `make_diagram.py` | Regenerates `architecture-{light,dark}.svg` |

## Notes from building it

* **Cloudflare hid the signed-in email.** Email Obfuscation (part of Scrape
  Shield, on by default) rewrote `allowed@<zone>` on the demo page as
  `[email protected]`. The page wraps that cell in `<!--email_off-->`
  markers instead of turning the feature off for the whole zone.
* **Access refuses with a 200, not a 403.** A user the policy doesn't
  admit lands back on the Access sign-in page with "That account does not
  have access."
* **`auto_redirect_to_identity` is JavaScript.** The Access sign-in page
  still loads, and a script on it sends the browser on to Cognito.
* **snapd can't reach the Snap Store during the first seconds of boot.**
  The connector's `snap install aws-cli` failed once with "unable to
  contact snap store" and worked a minute later, so it's retried. Snaps
  also install to `/snap/bin`, which isn't on cloud-init's `PATH`.
* **The sign-up test can't read mail.** `validate.sh` creates its
  throwaway account with the `SignUp` API and confirms it with
  `AdminConfirmSignUp`, which runs the same post-confirmation trigger as
  typing the emailed code. The client has a secret, so `SignUp` needs a
  `SECRET_HASH`: Base64(HMAC-SHA256(secret, username + client ID)).
* **The connector survives a reboot.** After `reboot-instances`, Docker
  restarted the container on its own and the tunnel was healthy again
  within about a minute and a half.
* **Timings** in us-east-1: the first apply took about 5 minutes of
  Terraform (the NAT gateway and the ALB, about 2 minutes each, in
  parallel). The tunnel was healthy about a minute after the connector
  booted.
