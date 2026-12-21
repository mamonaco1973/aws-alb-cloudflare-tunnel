# Zero Trust for AWS Apps — Cloudflare Tunnel, Cloudflare Access and Amazon Cognito (Web and SFTP)

This lab publishes **two web sites**, `site1` and `site2`, that run in
private AWS subnets **without opening a single inbound port**. A small `cloudflared` connector inside the
VPC dials *out* to Cloudflare and holds a **Cloudflare Tunnel** open.
Cloudflare sends requests for both sites' names back down that **one**
tunnel, but only after **Cloudflare Access** has signed the visitor in. The sign-in is
an **Amazon Cognito** user pool, plugged into Access as an OpenID Connect
identity provider, and only members of one Cognito group get through.
**You can create your own account** on the Cognito sign-in page: confirm
your email and a Cognito trigger adds you to that group. One path is the
exception: **`/healthz` is public** on both sites, for monitors. And
anything **inside the VPC** gets in without a login, recognised by the NAT
gateway's public IP.

The same tunnel also carries **SFTP**: `sftp.<zone>` reaches an SFTP
server behind an internal **Network Load Balancer** (layer 4, TCP 22), with
one user, one key, and no view of anything outside its own directory.

One `./apply.sh` builds all of it, with no console steps:

* **An ACM certificate per site**, for `site1.<your zone>` and
  `site2.<your zone>`, each validated through a DNS-only CNAME that
  Terraform writes into the Cloudflare zone.
* **A VPC with nothing listening on the internet:** per site, an
  **internal** ALB with that site's certificate and AWS's post-quantum TLS
  policy and an NGINX backend on HTTPS with its own self-signed
  certificate; plus one `cloudflared` connector for both. They are all in
  private subnets, and the NAT gateway is their only way out.
* **A Cognito user pool** with its hosted login page and **self sign-up**,
  an app client for Access, a group named `allowed`, a post-confirmation
  Lambda that adds every new account to that group, and two lab users: one
  in the group and one not.
* **Cloudflare Access**, with Cognito as the identity provider, an
  application per site, and one policy, shared by both, that admits the
  `allowed` group.
* **One Cloudflare Tunnel** with a route per site, a proxied CNAME per
  site (both pointing at the same tunnel), and the tunnel token in SSM
  Parameter Store for the connector.

`./apply.sh` then runs **`./validate.sh`**, which checks all of it and
signs in through the real browser flow as both users. The one in the group
gets site1, then site2 without typing the password again; the other is
turned away. It also signs up a throwaway
account, checks that it gets in, and deletes it. `./destroy.sh` removes
everything.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="architecture-dark.svg">
  <img alt="terraform apply creates one Cloudflare Tunnel with a route for each of two sites, an Access application per site with a Cognito user pool as the OIDC sign-in, and the DNS records. A browser connects over HTTPS to Cloudflare Access, signs in at the Cognito hosted login, and members of the Cognito group allowed get through. Cloudflare sends each request down the one tunnel, which the cloudflared connector in a private subnet dialed out through the NAT gateway; the connector picks the site by host name and checks that site's internal ALB certificate, and each ALB forwards over HTTPS to its own NGINX backend. Nothing in the VPC accepts inbound connections from the internet." src="architecture-light.svg">
</picture>

Regenerate the diagrams with `python make_diagram.py`.

## How it fits together

### Two sites, one tunnel

| | site1 | site2 |
|---|---|---|
| URL | `https://site1.<zone>/` | `https://site2.<zone>/` |
| DNS | CNAME → `<tunnel-id>.cfargotunnel.com` | CNAME → **the same** `<tunnel-id>.cfargotunnel.com` |
| Tunnel route | `site1.<zone>` → site1's ALB | `site2.<zone>` → site2's ALB |
| Certificate | ACM, `site1.<zone>` | ACM, `site2.<zone>` |
| Internal ALB and NGINX | its own (green page) | its own (blue page) |
| Access application | its own, same policy | its own, same policy |
| Connector, tunnel token, Cognito | shared | shared |

Both names point at the same tunnel. Cloudflare sends every request for
either name down it, and `cloudflared` looks at the **host name** and takes
the first route that matches:

```hcl
ingress = [
  { hostname = "site1.<zone>", service = "https://<site1's internal ALB>", ... },
  { hostname = "site2.<zone>", service = "https://<site2's internal ALB>", ... },
  { service  = "http_status:404" },        # any other name
]
```

In Terraform the sites are one list, `sites = ["site1", "site2"]` in
`01-lab/main.tf`, and everything per site is a `for_each` over it. Adding
`site3` is one more entry in that list: Terraform adds its certificate,
ALB, backend, route, DNS record and Access app, and the tunnel and
connector stay as they are.

**Single sign-on comes for free.** Each site is its own Access application
with its own session, so the first visit to `site2` still goes through
Access and Cognito. But Cognito remembers you from `site1` and sends you
straight back, so you never see the password form again. `validate.sh`
checks exactly that.

### What a visitor goes through

1. **`https://site1.<zone>/`** resolves to Cloudflare's edge. The record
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
   on `site1.<zone>` and sends the browser back. `denied@<zone>` signs
   in just as successfully and is shown "That account does not have
   access."
5. **Cloudflare** forwards the request down the tunnel, adding
   `Cf-Access-Jwt-Assertion` (a signed token for this app) and
   `Cf-Access-Authenticated-User-Email`.
6. **`cloudflared`** checks that token itself, then connects to the
   route for `site1.<zone>`, connects to site1's internal ALB over HTTPS,
   and checks that ALB's ACM certificate against `site1.<zone>`.
7. **The ALB** forwards to NGINX over HTTPS. The page shows who signed in,
   the `CF-Ray`, and the TLS version of each hop.

### The exception: a public `/healthz`

Every page needs a sign-in except `https://<site>.<zone>/healthz`, which
anyone can fetch:

```
$ curl https://site1.<zone>/healthz
{"status":"ok","site":"site1","instance":"i-0940caa6fd229d046","az":"us-east-1a"}
```

Opening one path takes changes in **three** places, because three layers
each have to let it through:

| Layer | File | What it does for `/healthz` |
|---|---|---|
| **Cloudflare Access**: who must sign in | `access.tf` | A second Access application per site, on `<site>.<zone>/healthz`, with a **Bypass** policy for everyone. When several apps match, Access uses the most specific, so `/healthz` skips the sign-in and every other path still uses the site's main app. Access paths match as prefixes, so `/healthz/anything` is bypassed too. |
| **The tunnel**: which route, and is a token needed | `tunnel.tf` | A route for `hostname = <site>.<zone>`, `path = "^/healthz$"`, listed **before** the site's main route and **without** the Access token check. Bypassed requests carry no Access token, so the main route's check would refuse them. `path` is a regular expression and `cloudflared` takes the first route that matches. |
| **NGINX**: what answers | `scripts/backend.sh.tpl` | `location = /healthz` returns a small JSON file written at boot. `/health` (no z) is the ALB's own health check and never leaves the VPC. |

The two Cloudflare layers back each other up. Access bypasses everything
under `/healthz/`, but the tunnel's route matches exactly `/healthz`, so
`/healthz/x` falls through to the main route and its token check, and gets
**403**. A bypassed path is open to the whole internet, so keep it to
things that are safe for anyone to see: here, "ok" plus the site and
instance names.

### The second exception: requests from the VPC

Something inside the VPC (a script on a backend, a monitor, another
service) that calls `https://site1.<zone>/` leaves through the NAT
gateway, so Cloudflare sees the **NAT gateway's public IP** as the client.
A third Access policy admits that address with no sign-in:

```hcl
resource "cloudflare_zero_trust_access_policy" "from_vpc" {
  decision = "non_identity"                 # "Service Auth" in the dashboard
  include  = [{ ip = { ip = "${aws_eip.nat.public_ip}/32" } }]
}
```

It's listed **first** on each site's Access application; anyone else falls
through to the Cognito group policy.

```
# on a backend, over SSM
$ curl -s https://checkip.amazonaws.com
100.51.190.179                            # the NAT gateway's Elastic IP
$ curl -s -o /dev/null -w '%{http_code}\n' https://site1.<zone>/
200                                       # no login

# from anywhere else
$ curl -s -o /dev/null -w '%{http_code}\n' https://site1.<zone>/
302                                       # to the Access login
```

**Why Service Auth and not Bypass.** Both skip the login page, but they
differ in one way that matters here:

| Decision | Login page | Access token (`Cf-Access-Jwt-Assertion`) | Through the tunnel's main route |
|---|---|---|---|
| Bypass | no | **none** | refused (403): `cloudflared` requires a token |
| Service Auth (`non_identity`) | no | **issued** | accepted |

`/healthz` can use Bypass because it has its own tunnel route without the
token check. Whole sites can't, unless the tunnel stopped checking tokens
for everyone, so the VPC exception uses Service Auth and the origin check
stays on. The page's "Signed in as" is empty for these requests: they were
admitted by address, not by a person.

An IP rule trusts everything that leaves through that address. Here that
is only this VPC's own instances, and the address is an Elastic IP that
stays the same for the life of the lab.

### SFTP through the same tunnel

Web traffic is HTTP, which Cloudflare's edge understands. SFTP is SSH, raw
TCP, so it travels differently:

```
sftp client ──ProxyCommand: cloudflared access ssh──> Cloudflare Access
   ──> the same tunnel ──> cloudflared connector ──TCP 22──> internal NLB ──> SFTP server
```

* **The tunnel route** is `sftp.<zone>` → `ssh://<internal NLB>:22`.
  `ssh://` tells `cloudflared` to carry the SSH stream as it is; there's no
  certificate on this path, because SSH has its own keys. The Access token
  check is on, as for the web routes.
* **The client needs `cloudflared` too.** `cloudflared access ssh` is the
  SSH `ProxyCommand`: it signs in to Access, then carries the SSH
  connection to Cloudflare, which sends it down the tunnel. There's no
  other way in.
* **The NLB** is internal and layer 4: it forwards TCP 22 to the server
  and knows nothing about SSH. Its security group admits 22 from the
  connector only, and the server admits 22 from the NLB only.
* **Access** has an application for `sftp.<zone>` with two policies, in
  order: a **service token** (Service Auth) for scripts and `validate.sh`,
  then the Cognito `allowed` group for people. A person connecting for the
  first time gets a browser window to sign in; `cloudflared` keeps the
  token for the session.

**The user** (`sftpuser`, in `scripts/sftp.sh.tpl`):

| Restriction | How |
|---|---|
| key only | one public key, in `/etc/ssh/authorized_keys/sftpuser` (root-owned, outside the user's view); no password is ever set, and password logins are off for everyone |
| SFTP only | `ForceCommand internal-sftp`: no shell, no commands, no port, agent or X11 forwarding, no tunnels |
| own directory | `ChrootDirectory /sftp/sftpuser`: that is the user's `/`, it contains only `upload/`, and the user lands in `/upload`, the one place they can write. A chroot root must be owned by root, which is why uploads go one level down. |
| only this user | `AllowUsers sftpuser`: no other account can log in over SSH (administration is through SSM) |

What the user sees, with every escape attempt failing:

```
sftp> pwd
Remote working directory: /upload
sftp> cd /etc
stat remote: No such file or directory
sftp> ls -la /
drwxr-xr-x    ? root     root         4096 Dec 21 13:02 /.
drwxr-xr-x    ? root     root         4096 Dec 21 13:02 /..
drwxr-x---    ? 1001     1001         4096 Dec 21 13:07 /upload
sftp> get /etc/passwd
File "/etc/passwd" not found.
sftp> put /etc/hostname /hostname-test
dest open "/hostname-test": Permission denied

$ ssh ... sftpuser@sftp.<zone> id
This service allows sftp connections only.
```

**The key** is made by `apply.sh` on your machine with `ssh-keygen`
(ed25519): `keys/sftpuser` and `keys/sftpuser.pub`. Terraform reads only
the **public** key and puts it on the server, so the private key never
enters Terraform state, the repo (`keys/` is git-ignored) or AWS. A rerun
keeps the existing pair.

**Connecting**, as a person (a browser opens for the Cognito sign-in the
first time):

```bash
sftp -i keys/sftpuser \
  -o ProxyCommand="cloudflared access ssh --hostname %h" \
  sftpuser@sftp.mikes-cloudflare-labs.com
```

or with an `~/.ssh/config` entry:

```
Host sftp.mikes-cloudflare-labs.com
  User sftpuser
  IdentityFile ~/cloudenv/aws-alb-cloudflare-tunnel/keys/sftpuser
  ProxyCommand cloudflared access ssh --hostname %h
```

As a script, with the service token instead of a browser (the secret comes
from `terraform -chdir=01-lab output -raw sftp_token_secret`):

```bash
export TUNNEL_SERVICE_TOKEN_ID=<client id>  TUNNEL_SERVICE_TOKEN_SECRET=<secret>
sftp -i keys/sftpuser -o ProxyCommand="cloudflared access ssh --hostname %h" \
  sftpuser@sftp.mikes-cloudflare-labs.com
```

### Why nothing is open

| Security group | Inbound |
|---|---|
| connector | **none**; `cloudflared` only dials out (to Cloudflare on 7844, QUIC or HTTP/2) |
| internal ALBs (both) | 443 from the connector's security group |
| backends | 443 from the ALB's security group |
| SFTP NLB | 22 from the connector's security group |
| SFTP server | 22 from the NLB's security group |

No rule names an address range, not even Cloudflare's. `validate.sh`
check 9 proves it across the whole VPC. Compare that with putting the
Cloudflare proxy in front of a *public* ALB, where the ALB still has to
accept Cloudflare's IP ranges, and anyone who also proxies through
Cloudflare could reach it. Here the only path in is the tunnel, and the
tunnel only carries requests that Access signed for each site's app.

### Two checks at the origin, not just the edge

Each of the tunnel's routes, in `tunnel.tf`, does two things beyond
forwarding:

```hcl
origin_request = {
  origin_server_name = v.fqdn              # SNI + certificate name check
  access = {
    required  = true                       # refuse requests without a valid
    team_name = local.team_name            # Access token for THIS site's app
    aud_tag   = [cloudflare_zero_trust_access_application.lab[site].aud]
  }
}
```

* **The ACM certificate still matters.** The connector reaches the ALB by
  its internal DNS name, which isn't on the certificate, so it asks for
  `<site>.<zone>` instead and verifies the certificate against that. TLS
  verification stays on: a wrong or expired certificate is refused.
* **`cloudflared` verifies the Access token** on every request, against
  your team's signing keys and that site's application audience tag. Even
  a misconfigured Access policy at the edge couldn't deliver an unsigned
  request to an ALB, and a token for `site1` doesn't open `site2`.

### Creating your own account

1. Open `https://site1.<zone>/` (or `site2`) in a private window. Access sends you to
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
browsers (`validate.sh` checks it). The internal ALB uses
`ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09`, and `cloudflared`, a Go
program, offers ML-KEM by default, so the connector-to-ALB hop can be
post-quantum too.

## Prerequisites

* [An AWS Account](https://aws.amazon.com/console/)
* A **domain whose DNS is hosted at Cloudflare** (an active zone). This lab
  uses `mikes-cloudflare-labs.com`; set `ZONE_NAME` in `lab.env` to use
  your own. The sites are `site1.<zone>` and `site2.<zone>`; change the
  `sites` list in `01-lab/main.tf` for other names or more sites.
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
* For SFTP: `ssh-keygen` and `sftp` (OpenSSH), and
  [`cloudflared`](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/)
  on the client machine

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
2. Makes the SFTP key pair in `keys/` if it isn't there yet.
3. `terraform apply` in `01-lab/` (78 resources).
4. Waits for each target group (both sites and the SFTP NLB) to report its
   backend healthy.
5. Waits for Cloudflare to report the tunnel **healthy**, meaning the
   connector has booted, read its token and dialed out.
6. Runs `validate.sh`, which ends by printing both users' passwords.

## Validate

```bash
./validate.sh
```

```
============================================================
Cloudflare Tunnel + Access + Cognito Lab - Validation Output
============================================================

NOTE: site1:        https://site1.mikes-cloudflare-labs.com/
NOTE: site2:        https://site2.mikes-cloudflare-labs.com/
NOTE: Tunnel:       84fdb892-50d4-4139-a911-df3c3b97a6e5 (one, shared)
NOTE: Team domain:  bold-violet-215c.cloudflareaccess.com
NOTE: Login page:   https://alb-cft-133671.auth.us-east-1.amazoncognito.com/

#  Check               Result                                             Status
-- ------------------  -------------------------------------------------  ------
1  site1 record        proxied CNAME -> 84fdb892....cfargotunnel.com      PASS
2  site1 certificate   ISSUED 8647d293..., on the ALB, CNAME in place     PASS
3  site1 ALB           internal: private addresses only                   PASS
4  site1 /healthz      public 200 (i-0940caa6fd229d046), /healthz/x 403   PASS
5  site2 record        proxied CNAME -> 84fdb892....cfargotunnel.com      PASS
6  site2 certificate   ISSUED b5b6b3fe..., on the ALB, CNAME in place     PASS
7  site2 ALB           internal: private addresses only                   PASS
8  site2 /healthz      public 200 (i-02bff22597109e8e4), /healthz/x 403   PASS
9  No inbound          no ingress from any address range                  PASS
10 Tunnel              healthy, 4 conns, routes: site1 site2 sftp         PASS
11 Access gate         site1 site2 -> 302 to bold-violet-215c...          PASS
12 From the VPC        from 100.51.190.179: site1 site2 200, no sign-in   PASS
13 Login page          Cognito hosted login (alb-cft-133671)              PASS
14 allowed -> site1    site1 page as allowed, ALB->backend TLSv1.3        PASS
15 allowed -> site2    site2 page, no password (single sign-on)           PASS
16 denied              signed in, Access: no access (not in group)        PASS
17 Self sign-up        new account in allowed, reached site1              PASS
18 sftp record + NLB   CNAME -> tunnel, internal NLB, target healthy      PASS
19 SFTP login          key login, put + ls in /upload, / = {upload}       PASS
20 SFTP no shell       refused: "This service allows sftp ... only"       PASS
21 SFTP needs Access   no token: 302 to the Access sign-in                PASS
22 Key exchange        X25519MLKEM768 at the edge                         PASS

NOTE: Create your own account on any site (Sign up on the Cognito
NOTE: page; the code comes from no-reply@verificationemail.com),
NOTE: or sign in with:
NOTE:   allowed@mikes-cloudflare-labs.com  <password>  (allowed)
NOTE:   denied@mikes-cloudflare-labs.com   <password>  (denied)

NOTE: All checks passed. 2 sites share one tunnel, and each is
NOTE: reachable only through Cloudflare Access (Cognito sign-in).
```

| # | Check | What it proves |
|---|---|---|
| 1, 5 | site record | `<site>.<zone>` is a proxied CNAME to the one tunnel |
| 2, 6 | site certificate | the validation CNAME is DNS only with ACM's value, the certificate is `ISSUED`, and the site's ALB uses it |
| 3, 7 | site ALB | the site's ALB is `internal` |
| 4, 8 | site /healthz | `/healthz` answers 200 with that site's JSON and no sign-in, while `/healthz/x` is refused |
| 9 | No inbound | no security group in the VPC admits any address range |
| 10 | Tunnel | Cloudflare reports the tunnel healthy, and its config has routes for every site and SFTP |
| 11 | Access gate | without a session, every site redirects to the Access sign-in |
| 12 | From the VPC | `curl` on a backend (run over SSM) leaves through the NAT gateway, and every site answers 200 with no sign-in |
| 13 | Login page | Access hands the browser to the Cognito hosted login |
| 14 | allowed -> site1 | the full sign-in (Access, Cognito form, callback) ends on site1's page, which names the user and shows the HTTPS hops |
| 15 | allowed -> site2 | in the same browser, site2 opens without the password form (single sign-on) and shows site2's page |
| 16 | denied | the same sign-in ends at Access's "That account does not have access." |
| 17 | Self sign-up | an account created through Cognito's sign-up API and confirmed is added to `allowed` by the trigger and reaches site1; it's deleted afterwards |
| 18 | sftp record + NLB | `sftp.<zone>` is a proxied CNAME to the tunnel, the NLB is internal, and its target is healthy |
| 19 | SFTP login | with the service token and the key, through Access and the tunnel: `put` and `ls` in `/upload`, and `/` holds only `upload` (chroot) |
| 20 | SFTP no shell | the same user asking to run a command is refused: "This service allows sftp connections only." |
| 21 | SFTP needs Access | without the token, `sftp.<zone>` redirects to the Access sign-in |
| 22 | Key exchange | an ML-KEM-only client negotiates `X25519MLKEM768` with the edge |

Checks 13–17 drive the browser flow with `curl`. Access's sign-in page
forwards to Cognito with JavaScript, so `validate.sh` takes the same
Cognito link from the page, as a browser would.

## Teardown

```bash
./destroy.sh
```

One `terraform destroy` removes everything the lab made, in AWS and at
Cloudflare: the VPC and everything in it, the ACM certificate, the SSM
parameter, both sites' ALBs and backends, the SFTP NLB and server, the Cognito pool and every account in it (including ones you
signed up), the post-confirmation Lambda, the tunnel and its route, the
Access applications, policies, service token and identity provider, and all
five DNS records.
The zone, its other records and the Zero Trust organization are never
touched. `CLOUDFLARE_API_TOKEN` must still be set. The SFTP key pair in
`keys/` stays on your machine; delete it if you don't want the next build
to reuse it.

## Cost

Per hour while the lab is up, in us-east-1:

* two internal ALBs and one internal NLB (about $0.0225 an hour each,
  plus a small capacity-unit charge)
* a NAT gateway ($0.045 an hour plus $0.045 per GB through it)
* four `t3.micro` instances, two backends, the SFTP server and the
  connector (about $0.0104 an hour each), with 8 GiB volumes
* a public IPv4 address for the NAT gateway ($0.005 an hour)

That is roughly **$0.17 an hour**; each extra site adds an ALB and an
instance, about $0.035 an hour. The ACM certificate, the SSM parameter
(standard tier), the Lambda and Cognito (well within its free tier of
monthly active users) cost nothing here. Cloudflare Tunnel and Access
are free on the Zero Trust Free plan, up to 50 users.

## Files

| Path | Purpose |
|------|---------|
| `lab.env` | `ZONE_NAME`, sourced by the scripts and passed to Terraform |
| `01-lab/main.tf` | Providers (AWS, Cloudflare, random, archive), inputs including the `sites` list, zone and Zero Trust organization lookups |
| `01-lab/cert.tf` | Per site: the ACM certificate, its DNS-only validation record at Cloudflare, the wait for `ISSUED` |
| `01-lab/network.tf` | VPC, one public and two private subnets, NAT gateway, security groups (no inbound from any address) |
| `01-lab/backend.tf` | Backend role (SSM only) and, per site, a private Ubuntu 26.04 NGINX instance |
| `01-lab/alb.tf` | Per site: internal ALB, target group, `:443` listener (post-quantum policy) |
| `01-lab/tunnel.tf` | The one tunnel, its token, two routes per site (`/healthz` without the token check, then everything else with it), the SFTP route (`ssh://` to the NLB) and a proxied CNAME per site |
| `01-lab/connector.tf` | The token in SSM Parameter Store, the connector role and instance |
| `01-lab/cognito.tf` | User pool with self sign-up, hosted login domain, app client for Access, the `allowed` group, two lab users |
| `01-lab/signup.tf` | The post-confirmation Lambda that adds new accounts to `allowed`, its role and Cognito's permission to call it |
| `01-lab/code/post_confirmation.py` | The trigger's code |
| `01-lab/sftp.tf` | SFTP: the internal NLB, the SFTP server, their security groups, `sftp.<zone>`, its Access app, the service token and its policy |
| `01-lab/scripts/sftp.sh.tpl` | The SFTP server's boot: the user, the chroot, the key, the sshd drop-in |
| `keys/` | The SFTP key pair, made by `apply.sh` (git-ignored; never committed) |
| `01-lab/access.tf` | Cognito as an OIDC identity provider, the shared group policy, an Access application per site, and the two exceptions: a Bypass policy and a `/healthz` application per site, and a Service Auth policy for the NAT gateway's IP |
| `01-lab/outputs.tf` | Values for the scripts; the lab users' passwords and the app client secret (sensitive) |
| `01-lab/scripts/connector.sh.tpl` | Connector boot: the token from SSM, Docker and Compose, `compose.yaml` running the pinned `cloudflared` image |
| `01-lab/scripts/backend.sh.tpl` | A backend's ten-year self-signed certificate, NGINX on 443, and the demo page in the site's colour |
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
* **SFTP needed no change to the tunnel or the connector** beyond one
  more route: the same `cloudflared` carries HTTP and SSH. The SFTP
  pieces were 11 new resources and passed on the first apply.
* **`sftp -b` stops at the first failing command.** Prefix a batch line
  with `-` to keep going, as the escape test above did.
* **The first `/healthz` run failed on a check, not the lab.** The tunnel
  check compared route host names with the site list, and each site now
  has two routes. It compares the set of names now.
* **Going from one site to two on the running lab** took one apply of
  about 5½ minutes (18 added, 3 changed, 8 replaced) after moving the
  single resources onto `site1` with `terraform state mv`. The tunnel, the
  connector and Cognito were untouched; only `site1`'s renamed pieces were
  replaced.
* **Timings** in us-east-1: the first apply took about 5 minutes of
  Terraform (the NAT gateway and the ALB, about 2 minutes each, in
  parallel). The tunnel was healthy about a minute after the connector
  booted.
