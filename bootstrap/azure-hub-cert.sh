#!/usr/bin/env bash
# Private CA and server certificate for the hub nodes of the Azure full root. The
# Application Gateway trusts the CA. The hub nodes read the server certificate and
# key from the hub Key Vault secret "<name root>-hub-tls" (JSON: cert, key, ca).
#
# A run without an argument never replaces a stored certificate. --renew signs a
# new server certificate with the same CA. --new-ca makes a new CA and a new
# server certificate (README, Hub server certificate).
#
# The CA key stays on this host in hub-ca.local.key (mode 0600). It never goes to
# a store or to Terraform. Keep a safe copy: without it, a renewal needs a new CA.
#
# Needs HUB_DOMAIN, VAULT_AZURE_URL (terraform output hub_key_vault_url) and, when
# set for the deployment, RESOURCE_PREFIX from answers.env, and ambient `az` auth.
set -euo pipefail
umask 077

renew=0
new_ca=0
case "${1:-}" in
"") ;;
--renew) renew=1 ;;
--new-ca) new_ca=1 ;;
*) echo "usage: $0 [--renew | --new-ca]" >&2; exit 2 ;;
esac

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ -f "$here/answers.env" ]] || { echo "run 'make interview' and edit answers.env first"; exit 1; }
# shellcheck disable=SC1091
set -a; source "$here/answers.env"; set +a
# shellcheck disable=SC1091
source "$here/bootstrap/secrets-lib.sh"

: "${HUB_DOMAIN:?set HUB_DOMAIN in answers.env (the same value as the Terraform hub_domain)}"
: "${VAULT_AZURE_URL:?set VAULT_AZURE_URL in answers.env (terraform output hub_key_vault_url), also with a HashiCorp Vault}"
# The limit of a certificate common name (RFC 5280).
[[ ${#HUB_DOMAIN} -le 64 ]] || { echo "HUB_DOMAIN is longer than 64 characters and cannot be a certificate name" >&2; exit 1; }
# The gateway checks the certificate against the Terraform hub_domain.
tfvars="$here/clouds/azure/terraform/terraform.tfvars"
if [[ -f "$tfvars" ]]; then
  tf_domain="$(sed -n 's/^[[:space:]]*hub_domain[[:space:]]*=[[:space:]]*"\([^"]*\)".*$/\1/p' "$tfvars")"
  [[ -z "$tf_domain" || "$tf_domain" == "$HUB_DOMAIN" ]] || {
    echo "HUB_DOMAIN is $HUB_DOMAIN, but hub_domain in $tfvars is $tf_domain" >&2
    exit 1
  }
fi

secret="mountos${RESOURCE_PREFIX:+-$RESOURCE_PREFIX}-hub-tls"
vault_name="$(sed -E 's#https://([^./]+)\..*#\1#' <<<"$VAULT_AZURE_URL")"
ca_key="$here/hub-ca.local.key"
ca_crt="$here/hub-ca.local.crt"

tmp="$(mktemp -d)"
trap 'rm -f "${tmp:?}"/*; rmdir "$tmp"' EXIT

stored="$(store_read "$secret" SecretNotFound \
  az keyvault secret show --id "${VAULT_AZURE_URL%/}/secrets/$secret" --query value -o tsv)"

print_ca() { # $1 = CA certificate file
  echo "Set this in clouds/azure/terraform/terraform.tfvars:"
  echo
  echo "hub_backend_ca_pem = <<-EOT"
  cat "$1"
  echo "EOT"
}

if [[ "$stored" != "{}" && $renew -eq 0 && $new_ca -eq 0 ]]; then
  jq -er '.ca' <<<"$stored" >"$tmp/ca.crt"
  jq -er '.cert' <<<"$stored" >"$tmp/server.crt"
  # -text, not -checkhost: LibreSSL (macOS) has no -checkhost here.
  openssl x509 -in "$tmp/server.crt" -noout -text | tr -s ' ,' '\n\n' | grep -xF "DNS:$HUB_DOMAIN" >/dev/null || {
    echo "the stored certificate in $secret is not for $HUB_DOMAIN. Run with --renew." >&2
    exit 1
  }
  echo "==> $secret exists and stays ($(openssl x509 -in "$tmp/server.crt" -noout -enddate))"
  print_ca "$tmp/ca.crt"
  exit 0
fi

if [[ $renew -eq 1 ]]; then
  [[ -f "$ca_key" && -f "$ca_crt" ]] || { echo "--renew needs hub-ca.local.key and hub-ca.local.crt from the first run. Without them, use --new-ca." >&2; exit 1; }
  if [[ "$stored" != "{}" && "$(jq -er '.ca' <<<"$stored")" != "$(cat "$ca_crt")" ]]; then
    echo "hub-ca.local.crt is not the CA of $secret; not renewing" >&2
    exit 1
  fi
fi

# A new CA stays in the temporary folder until the store has its certificate, so
# a failed run keeps the present CA files.
sign_key="$ca_key"
sign_crt="$ca_crt"
if [[ $new_ca -eq 1 || ! -f "$ca_key" || ! -f "$ca_crt" ]]; then
  sign_key="$tmp/ca.key"
  sign_crt="$tmp/ca.crt"
  echo "==> new CA (10 years)"
  printf '%s\n' 'basicConstraints=critical,CA:TRUE' 'keyUsage=critical,keyCertSign,cRLSign' \
    'subjectKeyIdentifier=hash' >"$tmp/ca.ext"
  openssl req -new -newkey rsa:3072 -nodes -keyout "$tmp/ca.key" -out "$tmp/ca.csr" -subj "/CN=mountos hub CA" 2>/dev/null
  openssl x509 -req -sha256 -days 3650 -in "$tmp/ca.csr" -signkey "$tmp/ca.key" -extfile "$tmp/ca.ext" -out "$tmp/ca.crt" 2>/dev/null
fi

echo "==> new server certificate for $HUB_DOMAIN (825 days)"
printf '%s\n' 'basicConstraints=critical,CA:FALSE' 'keyUsage=critical,digitalSignature,keyEncipherment' \
  'extendedKeyUsage=serverAuth' "subjectAltName=DNS:$HUB_DOMAIN" >"$tmp/server.ext"
openssl req -new -newkey rsa:2048 -nodes -keyout "$tmp/server.key" -out "$tmp/server.csr" -subj "/CN=$HUB_DOMAIN" 2>/dev/null
openssl x509 -req -sha256 -days 825 -in "$tmp/server.csr" -CA "$sign_crt" -CAkey "$sign_key" \
  -set_serial "0x$(openssl rand -hex 16)" -extfile "$tmp/server.ext" -out "$tmp/server.crt" 2>/dev/null
openssl verify -CAfile "$sign_crt" "$tmp/server.crt" >/dev/null

# One secret, so the certificate, the key and the CA always belong together. The
# values go through files, never argv.
jq -n --rawfile cert "$tmp/server.crt" --rawfile key "$tmp/server.key" --rawfile ca "$sign_crt" \
  '{cert:$cert, key:$key, ca:($ca | rtrimstr("\n"))}' >"$tmp/secret.json"
az keyvault secret set --vault-name "$vault_name" --name "$secret" --file "$tmp/secret.json" --encoding utf-8 --output none
echo "==> stored $secret"
# The old CA files stay, under a dated name.
if [[ "$sign_key" != "$ca_key" ]]; then
  stamp="$(date +%Y%m%d-%H%M%S)"
  for f in "$ca_key" "$ca_crt"; do
    [[ ! -f "$f" ]] || mv "$f" "$f.old-$stamp"
  done
  mv "$sign_key" "$ca_key"
  mv "$sign_crt" "$ca_crt"
fi
if [[ $renew -eq 1 ]]; then
  echo "The CA did not change. Restart appserv on each hub node, one at a time: sudo systemctl restart appserv"
else
  print_ca "$ca_crt"
fi
