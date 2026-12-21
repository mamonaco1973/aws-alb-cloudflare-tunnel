#!/bin/bash
# ==============================================================================
# validate.sh — check both sites, the one tunnel, and the Cognito sign-ins
#
# For each site (site1, site2):
#
#   <site> record        <site>.<zone> is a proxied CNAME to THE tunnel
#   <site> certificate   its DNS-only validation CNAME matches, ACM says
#                        ISSUED, and its ALB's :443 uses it
#   <site> ALB           its ALB is internal (private addresses only)
#   <site> /healthz      public: 200 with the site's JSON and no sign-in
#                        (Access bypass), while /healthz/x is refused
#
# Then, once for the lab:
#
#   No inbound           no security group in the VPC admits any address
#                        range; only other security groups
#   Tunnel               Cloudflare reports the one tunnel healthy, with
#                        a route for every site
#   Access gate          without a session, every site redirects to the
#                        Access login on the team domain
#   From the VPC         curl on a backend (over SSM) leaves through
#                        the NAT gateway; Access admits that IP without
#                        a sign-in (Service Auth), so every site is 200
#   Login page           Access sends the browser on to the Cognito
#                        hosted login
#   allowed -> site1     signs in and gets site1's page, which names the
#                        user and the site
#   allowed -> site2     same browser: site2 opens WITHOUT a password
#                        (single sign-on), and shows site2's page
#   denied               signs in, and Access refuses (not in "allowed")
#   Self sign-up         a throwaway account made through Cognito's
#                        sign-up API and confirmed lands in "allowed"
#                        (post-confirmation trigger) and reaches site1;
#                        it is then deleted
#   sftp record + NLB    sftp.<zone> is a proxied CNAME to the tunnel,
#                        the NLB is internal, its target is healthy
#   SFTP login           key login through Access (service token) and
#                        the tunnel: put + ls in /upload, and "/" holds
#                        only upload (chroot)
#   SFTP no shell        the same user asking for a command is refused
#   SFTP needs Access    without the token, sftp.<zone> redirects to
#                        the Access sign-in
#   Key exchange         the edge negotiates X25519MLKEM768 (needs
#                        OpenSSL 3.5+ here)
#
# The sign-in checks run the whole browser flow with curl: Access, the
# Cognito login form, the callback to the team domain, and back.
#
# DNS checks ask one of the zone's Cloudflare name servers directly, and
# requests to the sites go to edge addresses from it, so a local DNS cache
# from an earlier run cannot fail them.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

source ./lab.env

export AWS_DEFAULT_REGION="us-east-1"
export AWS_REGION="us-east-1"

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
  echo "ERROR: CLOUDFLARE_API_TOKEN is not set; several checks read the"
  echo "       records and the tunnel from the Cloudflare API."
  exit 1
fi

# ------------------------------------------------------------------------------
# Lab values
# ------------------------------------------------------------------------------
# With no state, terraform output warns and still exits 0 with nothing on
# stdout. One call for all values: each takes about three seconds.
# ------------------------------------------------------------------------------

outputs=$(terraform -chdir=01-lab output -json 2>/dev/null || echo '{}')
out() {
  jq -r --arg k "$1" '.[$k].value // empty' <<<"${outputs}"
}
# site SITE FIELD — a value from the sites output.
site() {
  jq -r --arg s "$1" --arg f "$2" '.sites.value[$s][$f] // empty' \
    <<<"${outputs}"
}

mapfile -t sites < <(jq -r '.sites.value // {} | keys[]' <<<"${outputs}")
zone_id=$(out zone_id)
account_id=$(out account_id)
team=$(out team_domain)
tunnel_id=$(out tunnel_id)
cognito=$(out cognito_domain)
pool_id=$(out user_pool_id)
client_id=$(out app_client_id)
client_secret=$(out app_client_secret)

if [[ ${#sites[@]} -eq 0 || -z "${tunnel_id}" ]]; then
  echo "ERROR: The lab is not deployed. Run ./apply.sh first."
  exit 1
fi
first=${sites[0]}
first_fqdn=$(site "${first}" fqdn)

user_email() { jq -r --arg u "$1" '.lab_users.value[$u].email' <<<"${outputs}"; }
user_pass() { jq -r --arg u "$1" '.lab_users.value[$u].password' <<<"${outputs}"; }

cf_api() {
  curl -sS --max-time 20 -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/$1"
}

ns=$(dig +short NS "${ZONE_NAME}" | sed 's/\.$//' | sort | head -n 1 || true)

# One edge address per site, straight from the zone's name server, and
# the matching curl --resolve options so every request below goes there.
declare -A edge_ip
resolve=()
for s in "${sites[@]}"; do
  f=$(site "${s}" fqdn)
  edge_ip[${s}]=$(dig +short A "${f}" @"${ns}" \
    | grep -E '^[0-9.]+$' | head -n 1 || true)
  if [[ -n "${edge_ip[${s}]}" ]]; then
    resolve+=(--resolve "${f}:443:${edge_ip[${s}]}")
  fi
done

echo ""
echo "============================================================"
echo "Cloudflare Tunnel + Access + Cognito Lab - Validation Output"
echo "============================================================"
echo ""
for s in "${sites[@]}"; do
  printf "NOTE: %-13s %s\n" "${s}:" "https://$(site "${s}" fqdn)/"
done
printf "NOTE: %-13s %s\n" "Tunnel:" "${tunnel_id} (one, shared)"
printf "NOTE: %-13s %s\n" "Team domain:" "${team}"
printf "NOTE: %-13s %s\n" "Login page:" "https://${cognito}/"
echo ""

failed=0
n=0

result() {
  local name=$1 detail=$2 ok=$3 status=PASS
  n=$((n + 1))
  if [[ "${ok}" == "skip" ]]; then
    status=SKIP
  elif [[ "${ok}" != "yes" ]]; then
    status=FAIL
    failed=$((failed + 1))
  fi
  printf "%-2s %-19s %-50s %s\n" "${n}" "${name}" "${detail:0:50}" "${status}"
}

lower() {
  tr '[:upper:]' '[:lower:]' <<<"${1%.}"
}

printf "%-2s %-19s %-50s %s\n" "#" "Check" "Result" "Status"
printf "%-2s %-19s %-50s %s\n" "--" "------------------" \
  "-------------------------------------------------" "------"

# ==============================================================================
# PER SITE
# ==============================================================================

for s in "${sites[@]}"; do
  fqdn=$(site "${s}" fqdn)

  # ----------------------------------------------------------------------------
  # Record: a proxied CNAME to the one tunnel
  # ----------------------------------------------------------------------------

  ok=no
  record=$(cf_api "zones/${zone_id}/dns_records?type=CNAME&name=${fqdn}" \
    | jq '.result[0] // {}')
  if [[ "$(jq -r '.content // empty' <<<"${record}")" != "${tunnel_id}.cfargotunnel.com" ]]; then
    detail="no CNAME to the tunnel"
  elif [[ "$(jq -r '.proxied' <<<"${record}")" != "true" ]]; then
    detail="not proxied: a tunnel needs the orange cloud"
  elif [[ -z "${edge_ip[${s}]}" ]]; then
    detail="no answer from ${ns}"
  else
    detail="proxied CNAME -> ${tunnel_id:0:8}....cfargotunnel.com"
    ok=yes
  fi
  result "${s} record" "${detail}" "${ok}"

  # ----------------------------------------------------------------------------
  # Certificate: validation CNAME, ISSUED, on the listener
  # ----------------------------------------------------------------------------

  ok=no
  cert_arn=$(site "${s}" certificate_arn)
  got=$(dig +short CNAME "$(site "${s}" validation_record_name)" @"${ns}" \
    | head -n 1 || true)
  status=$(aws acm describe-certificate --certificate-arn "${cert_arn}" \
    --query Certificate.Status --output text)
  in_use=$(aws elbv2 describe-listener-certificates \
    --listener-arn "$(site "${s}" https_listener_arn)" \
    --query "Certificates[?IsDefault].CertificateArn | [0]" --output text)
  if [[ "$(lower "${got}")" != "$(lower "$(site "${s}" validation_record_value)")" ]]; then
    detail="validation CNAME missing or wrong"
  elif [[ "${status}" != "ISSUED" ]]; then
    detail="ACM status ${status}"
  elif [[ "${in_use}" != "${cert_arn}" ]]; then
    detail="listener uses another certificate"
  else
    id=${cert_arn##*/}
    detail="ISSUED ${id%%-*}..., on the ALB, CNAME in place"
    ok=yes
  fi
  result "${s} certificate" "${detail}" "${ok}"

  # ----------------------------------------------------------------------------
  # ALB: internal
  # ----------------------------------------------------------------------------

  ok=no
  scheme=$(aws elbv2 describe-load-balancers \
    --load-balancer-arns "$(site "${s}" alb_arn)" \
    --query 'LoadBalancers[0].Scheme' --output text)
  if [[ "${scheme}" == "internal" ]]; then
    detail="internal: private addresses only"
    ok=yes
  else
    detail="${scheme}"
  fi
  result "${s} ALB" "${detail}" "${ok}"

  # ----------------------------------------------------------------------------
  # /healthz: the public exception
  # ----------------------------------------------------------------------------
  # No cookies, no sign-in: Access bypasses this one path and the tunnel
  # routes it without a token, so it must answer 200 with the site's own
  # JSON. A path below it must NOT get through: Access bypasses it too,
  # but the tunnel's /healthz rule matches that exact path only, so it
  # falls to the site's main rule, whose token check refuses it.
  # ----------------------------------------------------------------------------

  ok=no
  body=$(curl -sS --max-time 15 "${resolve[@]}" -w '\n%{http_code}' \
    "https://${fqdn}/healthz" 2>/dev/null || echo "000")
  code=${body##*$'\n'}
  json=${body%$'\n'*}
  below=$(curl -sS -o /dev/null --max-time 15 "${resolve[@]}" \
    -w '%{http_code}' "https://${fqdn}/healthz/x" 2>/dev/null || echo "000")
  if [[ "${code}" != "200" ]]; then
    detail="/healthz answered ${code}, not 200"
  elif [[ "$(jq -r '.site // empty' <<<"${json}" 2>/dev/null)" != "${s}" ]]; then
    detail="/healthz 200, but not ${s}'s JSON"
  elif [[ "${below}" == "200" ]]; then
    detail="/healthz/x is public too (200)"
  else
    detail="public 200 ($(jq -r .instance <<<"${json}")), /healthz/x ${below}"
    ok=yes
  fi
  result "${s} /healthz" "${detail}" "${ok}"
done

# ==============================================================================
# THE LAB
# ==============================================================================

# ------------------------------------------------------------------------------
# No inbound from any address
# ------------------------------------------------------------------------------
# Every ingress rule in the VPC must name a security group, not an
# address range. Nothing can then connect in from the internet, whatever
# else is wrong.
# ------------------------------------------------------------------------------

ok=no
vpc_id=$(aws elbv2 describe-load-balancers \
  --load-balancer-arns "$(site "${first}" alb_arn)" \
  --query 'LoadBalancers[0].VpcId' --output text)
open_rules=$(aws ec2 describe-security-groups \
  --filters "Name=vpc-id,Values=${vpc_id}" --output json \
  | jq '[.SecurityGroups[].IpPermissions[]
         | select((.IpRanges | length) > 0 or (.Ipv6Ranges | length) > 0)]
        | length')
if [[ "${open_rules}" == "0" ]]; then
  detail="no ingress from any address range"
  ok=yes
else
  detail="${open_rules} rule(s) admit an address range"
fi
result "No inbound" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# Tunnel: healthy, routes for every site
# ------------------------------------------------------------------------------
# Each site has two routes (/healthz and the rest), so the host names are
# compared as a set.
# ------------------------------------------------------------------------------

ok=no
tunnel=$(cf_api "accounts/${account_id}/cfd_tunnel/${tunnel_id}" \
  | jq '.result // {}')
t_status=$(jq -r '.status // "unknown"' <<<"${tunnel}")
t_conns=$(jq '[.connections[]?] | length' <<<"${tunnel}")
routes=$(cf_api "accounts/${account_id}/cfd_tunnel/${tunnel_id}/configurations" \
  | jq -r '[.result.config.ingress[]?.hostname // empty] | unique | join(",")')
want=$( (for s in "${sites[@]}"; do site "${s}" fqdn; done;
  jq -r '.sftp.value.fqdn' <<<"${outputs}") | sort | paste -sd,)
if [[ "${t_status}" != "healthy" || "${t_conns}" -eq 0 ]]; then
  detail="${t_status}, ${t_conns} connections"
elif [[ "${routes}" != "${want}" ]]; then
  detail="routes: ${routes:-none}"
else
  detail="healthy, ${t_conns} conns, routes: ${sites[*]} sftp"
  ok=yes
fi
result "Tunnel" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# Access gate, on every site
# ------------------------------------------------------------------------------

ok=yes
gated=()
for s in "${sites[@]}"; do
  f=$(site "${s}" fqdn)
  read -r code location < <(curl -sS -o /dev/null --max-time 15 \
    "${resolve[@]}" -w '%{http_code} %{redirect_url}\n' "https://${f}/" \
    2>/dev/null || echo "000 -")
  if [[ "${code}" == "302" \
        && "${location}" == "https://${team}/cdn-cgi/access/login/${f}"* ]]; then
    gated+=("${s}")
  else
    ok=no
    detail="${s}: ${code} -> ${location:0:30}"
  fi
done
if [[ "${ok}" == yes ]]; then
  detail="${gated[*]} -> 302 to ${team%%.*}..."
fi
result "Access gate" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# From the VPC: admitted by IP, no sign-in
# ------------------------------------------------------------------------------
# Run curl on the first site's backend over SSM. Its requests leave
# through the NAT gateway, so Cloudflare sees the NAT gateway's public
# IP, which the from_vpc policy (Service Auth) admits without a login.
# Every site must answer 200 with its own page, and the instance's egress
# address must be the NAT gateway's. The check above ("Access gate")
# already shows that the same URLs from here get the login instead.
# ------------------------------------------------------------------------------

ok=no
nat_ip=$(out nat_public_ip)
probe_script=$(cat <<SCRIPT
echo "egress \$(curl -s --max-time 10 https://checkip.amazonaws.com)"
for f in $(for s in "${sites[@]}"; do site "${s}" fqdn; done | paste -sd' '); do
  curl -s --max-time 15 -o /tmp/p.html -w "\$f %{http_code} " "https://\$f/"
  grep -o '<title>[^<]*</title>' /tmp/p.html || echo none
done
SCRIPT
)
cmd_id=$(aws ssm send-command \
  --instance-ids "$(site "${first}" backend_instance_id)" \
  --document-name AWS-RunShellScript \
  --parameters "commands=[\"echo $(base64 -w0 <<<"${probe_script}") | base64 -d | bash\"]" \
  --query Command.CommandId --output text 2>/dev/null || true)
vpc_out=""
if [[ -n "${cmd_id}" ]]; then
  aws ssm wait command-executed --command-id "${cmd_id}" \
    --instance-id "$(site "${first}" backend_instance_id)" 2>/dev/null || true
  vpc_out=$(aws ssm get-command-invocation --command-id "${cmd_id}" \
    --instance-id "$(site "${first}" backend_instance_id)" \
    --query StandardOutputContent --output text 2>/dev/null || true)
fi
egress=$(sed -n 's/^egress //p' <<<"${vpc_out}")
passed=0
for s in "${sites[@]}"; do
  grep -q "^$(site "${s}" fqdn) 200 <title>alb-cft ${s}</title>" \
    <<<"${vpc_out}" && passed=$((passed + 1))
done
if [[ -z "${vpc_out}" ]]; then
  detail="could not run curl on the backend over SSM"
elif [[ "${egress}" != "${nat_ip}" ]]; then
  detail="egress ${egress:-unknown}, not the NAT IP ${nat_ip}"
elif [[ ${passed} -ne ${#sites[@]} ]]; then
  detail="from ${nat_ip}: only ${passed}/${#sites[@]} sites answered 200"
else
  detail="from ${nat_ip}: ${sites[*]} 200, no sign-in"
  ok=yes
fi
result "From the VPC" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# The browser flow, with curl
# ------------------------------------------------------------------------------
# to_login JAR FQDN — GET https://FQDN/ and follow to the Access sign-in
# page on the team domain. That page sends the browser on to Cognito with
# JavaScript (auto_redirect_to_identity), so take the same link from it,
# an /oauth2/authorize URL with Access's state and PKCE challenge, and
# follow it. Prints the URL the flow stopped at: Cognito's /login form,
# or, if Cognito still has a session in JAR, wherever Access sent it next.
# The last page is left in ${work}/body.
#
# sign_in EMAIL PASSWORD FQDN — to_login, then POST the Cognito form
# (with the CSRF token from the page) and follow: the Access callback on
# the team domain checks the policy, then either sets the session on FQDN
# and returns to / (allowed) or shows a refusal (denied). Prints "<http
# code> <final URL>". One cookie jar per user, like a fresh browser each.
# ------------------------------------------------------------------------------

work=$(mktemp -d)
probe=""
cleanup() {
  if [[ -n "${probe}" ]]; then
    aws cognito-idp admin-delete-user --user-pool-id "${pool_id}" \
      --username "${probe}" >/dev/null 2>&1 || true
  fi
  rm -rf "${work}"
}
trap cleanup EXIT

to_login() {
  local jar=$1 fqdn=$2 page_url idp_url
  page_url=$(curl -sS -L --max-time 30 -c "${jar}" -b "${jar}" \
    "${resolve[@]}" -o "${work}/access.html" \
    -w '%{url_effective}' "https://${fqdn}/" 2>/dev/null || true)
  idp_url=$(grep -o "href=\"https://${cognito}/oauth2/authorize[^\"]*\"" \
    "${work}/access.html" 2>/dev/null | head -n 1 \
    | sed 's/^href="//; s/"$//; s/&amp;/\&/g' || true)
  if [[ -z "${idp_url}" ]]; then
    cp "${work}/access.html" "${work}/body" 2>/dev/null || true
    echo "${page_url:-nothing}"
    return
  fi
  curl -sS -L --max-time 30 -c "${jar}" -b "${jar}" "${resolve[@]}" \
    -o "${work}/login.html" -w '%{url_effective}' "${idp_url}" \
    2>/dev/null || true
  cp "${work}/login.html" "${work}/body" 2>/dev/null || true
}

sign_in() {
  local email=$1 password=$2 fqdn=$3 jar="${work}/jar-${1%%@*}" login_url csrf
  rm -f "${jar}" "${work}/body"
  login_url=$(to_login "${jar}" "${fqdn}")
  if [[ "${login_url}" != "https://${cognito}/login"* ]]; then
    echo "000 ${login_url}"
    return
  fi
  csrf=$(sed -n 's/.*name="_csrf" value="\([^"]*\)".*/\1/p' \
    "${work}/login.html" | head -n 1)
  curl -sS -L --max-time 30 -c "${jar}" -b "${jar}" "${resolve[@]}" \
    -o "${work}/body" -w '%{http_code} %{url_effective}\n' \
    --data-urlencode "_csrf=${csrf}" \
    --data-urlencode "username=${email}" \
    --data-urlencode "password=${password}" \
    --data-urlencode "signInSubmitButton=Sign in" \
    "${login_url}" 2>/dev/null || echo "000 -"
}

# A cell of the last page, with HTML comments (email_off) removed.
cell() {
  sed -e 's/<!--[^>]*-->//g' "${work}/body" 2>/dev/null \
    | sed -n "s/.*<td id=\"$1\">\([^<]*\)<.*/\1/p" | head -n 1
}

is_site_page() {
  grep -q "<title>alb-cft $1</title>" "${work}/body" 2>/dev/null
}

# ------------------------------------------------------------------------------
# Login page
# ------------------------------------------------------------------------------

ok=no
login_url=$(to_login "${work}/jar-probe" "${first_fqdn}")
if [[ "${login_url}" == "https://${cognito}/login"* ]]; then
  detail="Cognito hosted login (${cognito%%.*})"
  ok=yes
else
  detail="ended at ${login_url:0:40}"
fi
result "Login page" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# allowed -> the first site
# ------------------------------------------------------------------------------
# The page's cells are filled in by NGINX from headers: the user from
# Cf-Access-Authenticated-User-Email (added by Access), the protocol from
# X-Forwarded-Proto (added by the ALB) and the last hop from NGINX itself.
# ------------------------------------------------------------------------------

ok=no
allowed=$(user_email allowed)
read -r code final < <(sign_in "${allowed}" "$(user_pass allowed)" \
  "${first_fqdn}")
if [[ "${code}" == "200" ]] && is_site_page "${first}"; then
  user=$(cell user)
  hop=$(cell backend_tls)
  if [[ "${user}" == "${allowed}" && "$(cell proto)" == "https" \
        && "${hop}" == TLSv1.[23] ]]; then
    detail="${first} page as ${allowed%%@*}, ALB->backend ${hop}"
    ok=yes
  else
    detail="page, but user '${user}', hop '${hop}'"
  fi
else
  detail="${code} at ${final:0:40}"
fi
result "allowed -> ${first}" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# allowed -> every other site, same browser, no password
# ------------------------------------------------------------------------------
# Same cookie jar as the sign-in above. Each site is its own Access app,
# so Access still sends the browser through Cognito, but Cognito has a
# session from the first sign-in and returns at once: no login form. The
# check fails if the flow stops at Cognito's /login.
# ------------------------------------------------------------------------------

for s in "${sites[@]:1}"; do
  ok=no
  f=$(site "${s}" fqdn)
  rm -f "${work}/body"
  stop=$(to_login "${work}/jar-${allowed%%@*}" "${f}")
  if [[ "${stop}" == "https://${cognito}/login"* ]]; then
    detail="asked for the password again"
  elif is_site_page "${s}" && [[ "$(cell user)" == "${allowed}" ]]; then
    detail="${s} page, no password (single sign-on)"
    ok=yes
  else
    detail="ended at ${stop:0:40}"
  fi
  result "allowed -> ${s}" "${detail}" "${ok}"
done

# ------------------------------------------------------------------------------
# denied
# ------------------------------------------------------------------------------
# Cognito accepts the password; Access then refuses, because the ID token
# lists no "allowed" group. Access answers on its own sign-in page with
# "That account does not have access." (HTTP 200, not 403). Any outcome
# that shows a site page fails.
# ------------------------------------------------------------------------------

ok=no
denied=$(user_email denied)
read -r code final < <(sign_in "${denied}" "$(user_pass denied)" \
  "${first_fqdn}")
if grep -q "<title>alb-cft " "${work}/body" 2>/dev/null; then
  detail="reached a site page"
elif [[ "${final}" == "https://${team}/"* ]] \
     && grep -q "That account does not have access" "${work}/body"; then
  detail="signed in, Access: no access (not in group)"
  ok=yes
elif [[ "${final}" == "https://${cognito}/"* ]]; then
  detail="Cognito did not accept the sign-in"
else
  detail="${code} at ${final:0:40}"
fi
result "denied" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# Self sign-up
# ------------------------------------------------------------------------------
# What the hosted page's "Sign up" link does, through the API: SignUp
# creates an unconfirmed account and Cognito mails it a code. Instead of
# reading the mail, AdminConfirmSignUp confirms it, which runs the same
# post-confirmation trigger as entering the code. The account must then
# be in "allowed" and get through Access. It is deleted afterwards, even
# if a step fails (the EXIT trap).
#
# The code email goes to an address that receives no mail, and counts
# toward Cognito's 50 emails a day.
#
# The app client has a secret, so SignUp needs SECRET_HASH:
# Base64(HMAC-SHA256(secret, username + client id)).
# ------------------------------------------------------------------------------

ok=no
probe="signup-test-$(openssl rand -hex 3)@${ZONE_NAME}"
probe_pass="Lab$(openssl rand -hex 6)Q9"
hash=$(printf '%s' "${probe}${client_id}" \
  | openssl dgst -sha256 -hmac "${client_secret}" -binary | base64)
if ! aws cognito-idp sign-up --client-id "${client_id}" \
     --secret-hash "${hash}" --username "${probe}" \
     --password "${probe_pass}" \
     --user-attributes "Name=email,Value=${probe}" >/dev/null 2>&1; then
  detail="SignUp refused (self sign-up off?)"
elif ! aws cognito-idp admin-confirm-sign-up --user-pool-id "${pool_id}" \
     --username "${probe}" >/dev/null 2>&1; then
  detail="confirm failed (trigger error?)"
elif ! aws cognito-idp admin-list-groups-for-user \
     --user-pool-id "${pool_id}" --username "${probe}" \
     --query 'Groups[].GroupName' --output text | grep -qw allowed; then
  detail="confirmed, but not added to allowed"
else
  read -r code final < <(sign_in "${probe}" "${probe_pass}" "${first_fqdn}")
  if [[ "${code}" == "200" && "$(cell user)" == "${probe}" ]]; then
    detail="new account in allowed, reached ${first}"
    ok=yes
  else
    detail="in allowed, but ${code} at ${final:0:30}"
  fi
fi
aws cognito-idp admin-delete-user --user-pool-id "${pool_id}" \
  --username "${probe}" >/dev/null 2>&1 || true
probe=""
result "Self sign-up" "${detail}" "${ok}"

# ==============================================================================
# SFTP
# ==============================================================================
#
# sftp.<zone> goes through the same tunnel to an internal NLB and the SFTP
# server. The client side is cloudflared access ssh as the SSH
# ProxyCommand. validate.sh signs in to Access with the service token
# (no browser), passed in the environment, never on a command line.
# ------------------------------------------------------------------------------

sftp_fqdn=$(jq -r '.sftp.value.fqdn' <<<"${outputs}")
sftp_user=$(jq -r '.sftp.value.user' <<<"${outputs}")
sftp_key="keys/${sftp_user}"

# ------------------------------------------------------------------------------
# SFTP record and NLB
# ------------------------------------------------------------------------------

ok=no
record=$(cf_api "zones/${zone_id}/dns_records?type=CNAME&name=${sftp_fqdn}" \
  | jq '.result[0] // {}')
nlb_scheme=$(aws elbv2 describe-load-balancers \
  --load-balancer-arns "$(jq -r '.sftp.value.nlb_arn' <<<"${outputs}")" \
  --query 'LoadBalancers[0].[Type,Scheme]' --output text)
health=$(aws elbv2 describe-target-health \
  --target-group-arn "$(jq -r '.sftp.value.target_group_arn' <<<"${outputs}")" \
  --query 'TargetHealthDescriptions[0].TargetHealth.State' --output text)
if [[ "$(jq -r '.content // empty' <<<"${record}")" != "${tunnel_id}.cfargotunnel.com" \
      || "$(jq -r '.proxied' <<<"${record}")" != "true" ]]; then
  detail="no proxied CNAME to the tunnel"
elif [[ "${nlb_scheme}" != $'network\tinternal' ]]; then
  detail="NLB is ${nlb_scheme}"
elif [[ "${health}" != "healthy" ]]; then
  detail="SFTP server target is ${health}"
else
  detail="CNAME -> tunnel, internal NLB, target healthy"
  ok=yes
fi
result "sftp record + NLB" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# sftp_run BATCHFILE / ssh_run COMMAND — through Access and the tunnel
# ------------------------------------------------------------------------------
# A known_hosts file of our own, so the server's host key (new on every
# build) is accepted on first use without touching ~/.ssh.
# ------------------------------------------------------------------------------

export TUNNEL_SERVICE_TOKEN_ID TUNNEL_SERVICE_TOKEN_SECRET
TUNNEL_SERVICE_TOKEN_ID=$(jq -r '.sftp.value.token_client_id' <<<"${outputs}")
TUNNEL_SERVICE_TOKEN_SECRET=$(out sftp_token_secret)
ssh_opts=(-i "${sftp_key}" -o IdentitiesOnly=yes -o BatchMode=yes
  -o "UserKnownHostsFile=${work}/known_hosts"
  -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20
  -o "ProxyCommand=cloudflared access ssh --hostname %h")

sftp_run() {
  timeout 60 sftp "${ssh_opts[@]}" -b "$1" "${sftp_user}@${sftp_fqdn}" 2>&1
}

# ------------------------------------------------------------------------------
# SFTP login: upload, list, and the chroot
# ------------------------------------------------------------------------------
# The user lands in /upload, can write there, and "/" holds nothing but
# upload: the rest of the server does not exist for them. The test file
# is removed again in the same session.
# ------------------------------------------------------------------------------

ok=no
probe_file="validate-$(openssl rand -hex 3).txt"
echo "written by validate.sh" > "${work}/${probe_file}"
cat > "${work}/batch" <<BATCH
pwd
put ${work}/${probe_file} ${probe_file}
ls -1 /
ls -1
rm ${probe_file}
BATCH
if [[ ! -f "${sftp_key}" ]]; then
  detail="no private key at ${sftp_key}"
  sftp_out=""
else
  sftp_out=$(sftp_run "${work}/batch" || true)
fi
root_list=$(sed -n '/^sftp> ls -1 \/$/,/^sftp> ls -1$/p' <<<"${sftp_out}" \
  | grep -v '^sftp>' | sed 's#^/##' | paste -sd,)
if [[ -z "${sftp_out}" ]]; then
  [[ -f "${sftp_key}" ]] && detail="no answer through the tunnel"
elif ! grep -q "Remote working directory: /upload" <<<"${sftp_out}"; then
  detail="login failed: $(tail -n 1 <<<"${sftp_out}" | cut -c1-30)"
elif ! grep -qx "${probe_file}" <<<"${sftp_out}"; then
  detail="logged in, but the upload is missing"
elif [[ "${root_list}" != "upload" ]]; then
  detail="/ shows ${root_list:-nothing}: not chrooted"
else
  detail="key login, put + ls in /upload, / = {upload}"
  ok=yes
fi
result "SFTP login" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# No shell
# ------------------------------------------------------------------------------
# The same user, key and path, asking for a command instead of SFTP:
# ForceCommand internal-sftp answers with OpenSSH's refusal and nothing
# runs.
# ------------------------------------------------------------------------------

ok=no
shell_out=$(timeout 60 ssh "${ssh_opts[@]}" "${sftp_user}@${sftp_fqdn}" id \
  2>&1 || true)
if grep -q "uid=" <<<"${shell_out}"; then
  detail="a command ran: $(grep -o 'uid=[^ ]*' <<<"${shell_out}")"
elif grep -qi "sftp connections only" <<<"${shell_out}"; then
  detail="refused: \"This service allows sftp ... only\""
else
  detail="no answer: $(tail -n 1 <<<"${shell_out}" | cut -c1-30)"
fi
[[ "${detail}" == refused* ]] && ok=yes
result "SFTP no shell" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# SFTP needs Access
# ------------------------------------------------------------------------------
# Without a session or the token, the name answers like the web sites:
# a redirect to the Access sign-in, which is what cloudflared would open
# in a browser for a person.
# ------------------------------------------------------------------------------

ok=no
read -r code location < <(curl -sS -o /dev/null --max-time 15 \
  -w '%{http_code} %{redirect_url}\n' "https://${sftp_fqdn}/" \
  2>/dev/null || echo "000 -")
if [[ "${code}" == "302" \
      && "${location}" == "https://${team}/cdn-cgi/access/login/${sftp_fqdn}"* ]]; then
  detail="no token: 302 to the Access sign-in"
  ok=yes
else
  detail="${code} -> ${location:0:30}"
fi
result "SFTP needs Access" "${detail}" "${ok}"
unset TUNNEL_SERVICE_TOKEN_ID TUNNEL_SERVICE_TOKEN_SECRET

# ------------------------------------------------------------------------------
# Post-quantum key exchange, browser to edge
# ------------------------------------------------------------------------------

ok=no
if ! openssl list -kem-algorithms 2>/dev/null | grep -qi mlkem768; then
  detail="local OpenSSL has no ML-KEM (needs 3.5+)"
  ok=skip
else
  hs=$(timeout 15 openssl s_client -connect "${edge_ip[${first}]}:443" \
    -servername "${first_fqdn}" -groups X25519MLKEM768 </dev/null 2>&1 \
    || true)
  group=$(sed -n 's/.*Negotiated TLS1.3 group: *//p' <<<"${hs}" | head -n 1)
  if [[ "${group}" == "X25519MLKEM768" ]]; then
    detail="X25519MLKEM768 at the edge"
    ok=yes
  else
    detail="ML-KEM refused${group:+ (${group})}"
  fi
fi
result "Key exchange" "${detail}" "${ok}"

echo ""
echo "NOTE: Create your own account on any site (Sign up on the Cognito"
echo "NOTE: page; the code comes from no-reply@verificationemail.com),"
echo "NOTE: or sign in with:"
printf "NOTE:   %-34s %s\n" "${allowed}" "$(user_pass allowed)  (allowed)"
printf "NOTE:   %-34s %s\n" "${denied}" "$(user_pass denied)  (denied)"
echo ""

if [[ ${failed} -gt 0 ]]; then
  echo "ERROR: ${failed} check(s) failed."
  exit 1
fi
echo "NOTE: SFTP (a browser opens for the Cognito sign-in the first time):"
echo "NOTE:   sftp -i ${sftp_key} -o ProxyCommand=\"cloudflared access ssh --hostname %h\" ${sftp_user}@${sftp_fqdn}"
echo ""
echo "NOTE: All checks passed. ${#sites[@]} sites and SFTP share one tunnel, and"
echo "NOTE: each is reachable only through Cloudflare Access."
