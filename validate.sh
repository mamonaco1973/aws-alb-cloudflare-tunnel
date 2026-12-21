#!/bin/bash
# ==============================================================================
# validate.sh — check the tunnel, the lockdown and both Cognito sign-ins
#
#    1  Site record        <fqdn> is a proxied CNAME to the tunnel
#    2  Validation CNAME   DNS only, with the value ACM expects
#    3  ACM status         the certificate is ISSUED
#    4  Listener cert      the ALB's :443 uses that certificate
#    5  Internal ALB       the ALB's scheme is internal (private
#                          addresses only)
#    6  No inbound         no security group in the VPC admits any
#                          address range; only other security groups
#    7  Tunnel             Cloudflare reports the tunnel healthy, with
#                          live connections from the connector
#    8  Access gate        without a session, <fqdn> redirects to the
#                          Access login on the team domain
#    9  Login page         Access sends the browser straight to the
#                          Cognito hosted login
#   10  allowed@<zone>     signs in and gets the backend page, which
#                          names the user and shows the tunnel path
#   11  denied@<zone>      signs in, and Access refuses (not in the
#                          "allowed" group)
#   12  Self sign-up       a throwaway account made through Cognito's
#                          sign-up API and confirmed lands in
#                          "allowed" (post-confirmation trigger) and
#                          reaches the page; it is then deleted
#   13  Key exchange       the edge negotiates X25519MLKEM768 (needs
#                          OpenSSL 3.5+ here)
#
# Checks 10-12 run the whole browser flow with curl: Access, the Cognito
# login form, the callback to the team domain, and back.
#
# DNS checks ask one of the zone's Cloudflare name servers directly, and
# requests to <fqdn> go to an edge address from it, so a local DNS cache
# from an earlier run cannot fail them.
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

source ./lab.env

export AWS_DEFAULT_REGION="us-east-1"
export AWS_REGION="us-east-1"

if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
  echo "ERROR: CLOUDFLARE_API_TOKEN is not set; checks 1 and 7 read the"
  echo "       record and the tunnel from the Cloudflare API."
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

fqdn=$(out fqdn)
zone_id=$(out zone_id)
account_id=$(out account_id)
team=$(out team_domain)
tunnel_id=$(out tunnel_id)
cert_arn=$(out certificate_arn)
rr_name=$(out validation_record_name)
rr_value=$(out validation_record_value)
alb_arn=$(out alb_arn)
listener_arn=$(out https_listener_arn)
cognito=$(out cognito_domain)
pool_id=$(out user_pool_id)
client_id=$(out app_client_id)
client_secret=$(out app_client_secret)

if [[ -z "${cert_arn}" || -z "${alb_arn}" || -z "${tunnel_id}" ]]; then
  echo "ERROR: The lab is not deployed. Run ./apply.sh first."
  exit 1
fi

user_email() { jq -r --arg u "$1" '.lab_users.value[$u].email' <<<"${outputs}"; }
user_pass() { jq -r --arg u "$1" '.lab_users.value[$u].password' <<<"${outputs}"; }

cf_api() {
  curl -sS --max-time 20 -H "Authorization: Bearer ${CLOUDFLARE_API_TOKEN}" \
    "https://api.cloudflare.com/client/v4/$1"
}

cert=$(aws acm describe-certificate --certificate-arn "${cert_arn}" \
  --output json | jq '.Certificate')
alb=$(aws elbv2 describe-load-balancers --load-balancer-arns "${alb_arn}" \
  --output json | jq '.LoadBalancers[0]')
ns=$(dig +short NS "${ZONE_NAME}" | sed 's/\.$//' | sort | head -n 1 || true)
edge_ip=$(dig +short A "${fqdn}" @"${ns}" \
  | grep -E '^[0-9.]+$' | head -n 1 || true)

echo ""
echo "============================================================"
echo "Cloudflare Tunnel + Access + Cognito Lab - Validation Output"
echo "============================================================"
echo ""
printf "NOTE: %-13s %s\n" "Site:" "https://${fqdn}/"
printf "NOTE: %-13s %s\n" "Team domain:" "${team}"
printf "NOTE: %-13s %s\n" "Login page:" "https://${cognito}/"
printf "NOTE: %-13s %s\n" "Tunnel:" "${tunnel_id}"
printf "NOTE: %-13s %s\n" "ALB:" "$(jq -r '.DNSName' <<<"${alb}")"
printf "NOTE: %-13s %s\n" "Certificate:" "${cert_arn##*/}"
echo ""

failed=0

result() {
  local num=$1 name=$2 detail=$3 ok=$4 status=PASS
  if [[ "${ok}" == "skip" ]]; then
    status=SKIP
  elif [[ "${ok}" != "yes" ]]; then
    status=FAIL
    failed=$((failed + 1))
  fi
  printf "%-2s %-19s %-50s %s\n" "${num}" "${name}" "${detail:0:50}" "${status}"
}

lower() {
  tr '[:upper:]' '[:lower:]' <<<"${1%.}"
}

printf "%-2s %-19s %-50s %s\n" "#" "Check" "Result" "Status"
printf "%-2s %-19s %-50s %s\n" "--" "------------------" \
  "-------------------------------------------------" "------"

# ------------------------------------------------------------------------------
# 1 Site record
# ------------------------------------------------------------------------------

ok=no
record=$(cf_api "zones/${zone_id}/dns_records?type=CNAME&name=${fqdn}" \
  | jq '.result[0] // {}')
if [[ "$(jq -r '.content // empty' <<<"${record}")" != "${tunnel_id}.cfargotunnel.com" ]]; then
  detail="no CNAME to the tunnel"
elif [[ "$(jq -r '.proxied' <<<"${record}")" != "true" ]]; then
  detail="not proxied: a tunnel needs the orange cloud"
elif [[ -z "${edge_ip}" ]]; then
  detail="no answer from ${ns}"
else
  detail="proxied CNAME -> ${tunnel_id:0:8}....cfargotunnel.com"
  ok=yes
fi
result 1 "Site record" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# 2 Validation CNAME
# ------------------------------------------------------------------------------

ok=no
got=$(dig +short CNAME "${rr_name}" @"${ns}" | head -n 1 || true)
if [[ -z "${got}" ]]; then
  detail="not found"
elif [[ "$(lower "${got}")" == "$(lower "${rr_value}")" ]]; then
  detail="DNS only, matches what ACM expects"
  ok=yes
else
  detail="wrong value ${got}"
fi
result 2 "Validation CNAME" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# 3 ACM status
# ------------------------------------------------------------------------------

status=$(jq -r '.Status' <<<"${cert}")
ok=no
[[ "${status}" == "ISSUED" ]] && ok=yes
result 3 "ACM status" "${status}" "${ok}"

# ------------------------------------------------------------------------------
# 4 Listener certificate
# ------------------------------------------------------------------------------

ok=no
in_use=$(aws elbv2 describe-listener-certificates \
  --listener-arn "${listener_arn}" \
  --query "Certificates[?IsDefault].CertificateArn | [0]" --output text)
if [[ "${in_use}" == "${cert_arn}" ]]; then
  id=${cert_arn##*/}
  detail="ACM certificate ${id%%-*}..."
  ok=yes
else
  detail="another certificate: ${in_use##*/}"
fi
result 4 "Listener cert" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# 5 Internal ALB
# ------------------------------------------------------------------------------

ok=no
scheme=$(jq -r '.Scheme' <<<"${alb}")
if [[ "${scheme}" == "internal" ]]; then
  detail="internal: private addresses only"
  ok=yes
else
  detail="${scheme}"
fi
result 5 "Internal ALB" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# 6 No inbound from any address
# ------------------------------------------------------------------------------
# Every ingress rule in the VPC must name a security group, not an
# address range. Nothing can then connect in from the internet, whatever
# else is wrong.
# ------------------------------------------------------------------------------

ok=no
vpc_id=$(jq -r '.VpcId' <<<"${alb}")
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
result 6 "No inbound" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# 7 Tunnel
# ------------------------------------------------------------------------------

ok=no
tunnel=$(cf_api "accounts/${account_id}/cfd_tunnel/${tunnel_id}" \
  | jq '.result // {}')
t_status=$(jq -r '.status // "unknown"' <<<"${tunnel}")
t_conns=$(jq '[.connections[]?] | length' <<<"${tunnel}")
t_colos=$(jq -r '[.connections[]?.colo_name] | unique | join(",")' \
  <<<"${tunnel}")
if [[ "${t_status}" == "healthy" && "${t_conns}" -gt 0 ]]; then
  detail="healthy, ${t_conns} connections (${t_colos})"
  ok=yes
else
  detail="${t_status}, ${t_conns} connections"
fi
result 7 "Tunnel" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# 8 Access gate
# ------------------------------------------------------------------------------

ok=no
read -r code location < <(curl -sS -o /dev/null --max-time 15 \
  --resolve "${fqdn}:443:${edge_ip}" -w '%{http_code} %{redirect_url}\n' \
  "https://${fqdn}/" 2>/dev/null || echo "000 -")
if [[ "${code}" == "302" \
      && "${location}" == "https://${team}/cdn-cgi/access/login/"* ]]; then
  detail="302 to ${team%%.*}.../cdn-cgi/access/login"
  ok=yes
else
  detail="${code} -> ${location:0:40}"
fi
result 8 "Access gate" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# sign_in EMAIL PASSWORD — the browser flow, with curl
# ------------------------------------------------------------------------------
# Prints "<http code> <final URL>" and leaves the final body in
# ${work}/body. One cookie jar per user, like a fresh browser.
#
#   1  GET https://<fqdn>/ and follow to the Access sign-in page on the
#      team domain.
#   2  That page sends the browser on to Cognito with JavaScript
#      (auto_redirect_to_identity): take the same link from it, an
#      /oauth2/authorize URL with Access's state and PKCE challenge, and
#      follow it to Cognito's /login form. Cognito sets its CSRF cookie.
#   3  POST the form with the CSRF token from the page, the email and the
#      password, and follow: the Access callback on the team domain
#      checks the policy, then either sets the session on <fqdn> and
#      returns to / (allowed) or shows a refusal (denied).
# ------------------------------------------------------------------------------

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

# to_login JAR — steps 1 and 2; prints Cognito's /login URL, or where the
# flow stopped instead.
to_login() {
  local jar=$1 page_url idp_url
  page_url=$(curl -sS -L --max-time 30 -c "${jar}" -b "${jar}" \
    --resolve "${fqdn}:443:${edge_ip}" -o "${work}/access.html" \
    -w '%{url_effective}' "https://${fqdn}/" 2>/dev/null || true)
  idp_url=$(grep -o "href=\"https://${cognito}/oauth2/authorize[^\"]*\"" \
    "${work}/access.html" 2>/dev/null | head -n 1 \
    | sed 's/^href="//; s/"$//; s/&amp;/\&/g' || true)
  if [[ -z "${idp_url}" ]]; then
    echo "${page_url:-nothing}"
    return
  fi
  curl -sS -L --max-time 30 -c "${jar}" -b "${jar}" \
    -o "${work}/login.html" -w '%{url_effective}' "${idp_url}" \
    2>/dev/null || true
}

sign_in() {
  local email=$1 password=$2 jar="${work}/jar-${1%%@*}" login_url csrf
  rm -f "${jar}" "${work}/body"
  login_url=$(to_login "${jar}")
  if [[ "${login_url}" != "https://${cognito}/login"* ]]; then
    echo "000 ${login_url}"
    return
  fi
  csrf=$(sed -n 's/.*name="_csrf" value="\([^"]*\)".*/\1/p' \
    "${work}/login.html" | head -n 1)
  curl -sS -L --max-time 30 -c "${jar}" -b "${jar}" \
    --resolve "${fqdn}:443:${edge_ip}" -o "${work}/body" \
    -w '%{http_code} %{url_effective}\n' \
    --data-urlencode "_csrf=${csrf}" \
    --data-urlencode "username=${email}" \
    --data-urlencode "password=${password}" \
    --data-urlencode "signInSubmitButton=Sign in" \
    "${login_url}" 2>/dev/null || echo "000 -"
}

# A cell's text, with any HTML comments around it removed.
cell() {
  sed -e 's/<!--[^>]*-->//g' "${work}/body" \
    | sed -n "s/.*<td id=\"$1\">\([^<]*\)<.*/\1/p" | head -n 1
}

# ------------------------------------------------------------------------------
# 9 Login page
# ------------------------------------------------------------------------------

ok=no
login_url=$(to_login "${work}/jar-probe")
if [[ "${login_url}" == "https://${cognito}/login"* ]]; then
  detail="Cognito hosted login (${cognito%%.*})"
  ok=yes
else
  detail="ended at ${login_url:0:40}"
fi
result 9 "Login page" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# 10 allowed@<zone>
# ------------------------------------------------------------------------------
# The page's cells are filled in by NGINX from headers: the user from
# Cf-Access-Authenticated-User-Email (added by Access), the protocol from
# X-Forwarded-Proto (added by the ALB) and the last hop from NGINX itself.
# ------------------------------------------------------------------------------

ok=no
allowed=$(user_email allowed)
read -r code final < <(sign_in "${allowed}" "$(user_pass allowed)")
if [[ "${code}" == "200" ]] \
   && grep -q "<title>alb-cft backend</title>" "${work}/body"; then
  user=$(cell user)
  hop=$(cell backend_tls)
  if [[ "${user}" == "${allowed}" && "$(cell proto)" == "https" \
        && "${hop}" == TLSv1.[23] ]]; then
    detail="backend page as ${allowed%%@*}, ALB->backend ${hop}"
    ok=yes
  else
    detail="page, but user '${user}', hop '${hop}'"
  fi
else
  detail="${code} at ${final:0:40}"
fi
result 10 "${allowed%%@*} user" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# 11 denied@<zone>
# ------------------------------------------------------------------------------
# Cognito accepts the password; Access then refuses, because the ID token
# lists no "allowed" group. Access answers on its own sign-in page with
# "That account does not have access." (HTTP 200, not 403). Any outcome
# that shows the backend page fails.
# ------------------------------------------------------------------------------

ok=no
denied=$(user_email denied)
read -r code final < <(sign_in "${denied}" "$(user_pass denied)")
if grep -q "<title>alb-cft backend</title>" "${work}/body" 2>/dev/null; then
  detail="reached the backend page"
elif [[ "${final}" == "https://${team}/"* ]] \
     && grep -q "That account does not have access" "${work}/body"; then
  detail="signed in, Access: no access (not in group)"
  ok=yes
elif [[ "${final}" == "https://${cognito}/"* ]]; then
  detail="Cognito did not accept the sign-in"
else
  detail="${code} at ${final:0:40}"
fi
result 11 "${denied%%@*} user" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# 12 Self sign-up
# ------------------------------------------------------------------------------
# What the hosted page's "Sign up" link does, through the API: SignUp
# creates an unconfirmed account and Cognito mails it a code. Instead of
# reading the mail, AdminConfirmSignUp confirms it, which runs the same
# post-confirmation trigger as entering the code. The account must then
# be in "allowed" and get through Access. It is deleted afterwards, even
# if a step fails.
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
cleanup_probe() {
  aws cognito-idp admin-delete-user --user-pool-id "${pool_id}" \
    --username "${probe}" >/dev/null 2>&1 || true
}
trap 'cleanup_probe; rm -rf "${work}"' EXIT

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
  read -r code final < <(sign_in "${probe}" "${probe_pass}")
  if [[ "${code}" == "200" && "$(cell user)" == "${probe}" ]]; then
    detail="new account in allowed, reached the page"
    ok=yes
  else
    detail="in allowed, but ${code} at ${final:0:30}"
  fi
fi
cleanup_probe
result 12 "Self sign-up" "${detail}" "${ok}"

# ------------------------------------------------------------------------------
# 13 Post-quantum key exchange, browser to edge
# ------------------------------------------------------------------------------

ok=no
if ! openssl list -kem-algorithms 2>/dev/null | grep -qi mlkem768; then
  detail="local OpenSSL has no ML-KEM (needs 3.5+)"
  ok=skip
else
  hs=$(timeout 15 openssl s_client -connect "${edge_ip}:443" \
    -servername "${fqdn}" -groups X25519MLKEM768 </dev/null 2>&1 || true)
  group=$(sed -n 's/.*Negotiated TLS1.3 group: *//p' <<<"${hs}" | head -n 1)
  if [[ "${group}" == "X25519MLKEM768" ]]; then
    detail="X25519MLKEM768 at the edge"
    ok=yes
  else
    detail="ML-KEM refused${group:+ (${group})}"
  fi
fi
result 13 "Key exchange" "${detail}" "${ok}"

echo ""
echo "NOTE: Create your own account at https://${fqdn}/ (Sign up on the"
echo "NOTE: Cognito page; the code comes from no-reply@verificationemail.com),"
echo "NOTE: or sign in with:"
printf "NOTE:   %-34s %s\n" "${allowed}" "$(user_pass allowed)  (allowed)"
printf "NOTE:   %-34s %s\n" "${denied}" "$(user_pass denied)  (denied)"
echo ""

if [[ ${failed} -gt 0 ]]; then
  echo "ERROR: ${failed} check(s) failed."
  exit 1
fi
echo "NOTE: All checks passed. https://${fqdn}/ is reachable only through"
echo "NOTE: Cloudflare Access (Cognito sign-in) and the tunnel."
