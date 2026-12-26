#!/usr/bin/env bash
# Local test of the shell logic in the boot templates and the seed scripts. It
# takes the code under test from the real files. No cloud, no network.
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(dirname "$here")"
tmp="$(mktemp -d)" || exit 1
trap 'rm -f "${tmp:?}"/hub/bootstrap/* "${tmp:?}"/hub/* "${tmp:?}"/etc/* 2>/dev/null
  rm -f "${tmp:?}"/hub/clouds/azure/terraform/* 2>/dev/null
  rmdir "$tmp/hub/clouds/azure/terraform" "$tmp/hub/clouds/azure" "$tmp/hub/clouds" 2>/dev/null
  rmdir "$tmp/hub/bootstrap" "$tmp/hub" "$tmp/etc" 2>/dev/null
  rm -f "${tmp:?}"/seed/bootstrap/* "${tmp:?}"/seed/* "${tmp:?}"/bin/* 2>/dev/null
  rmdir "$tmp/seed/bootstrap" "$tmp/seed" "$tmp/bin" 2>/dev/null
  rm -f "${tmp:?}"/* 2>/dev/null; rmdir "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/seed/bootstrap"

fail=0
check() { # check <label> <command...>
  local label="$1"
  shift
  "$@" || { echo "FAIL: $label"; fail=1; }
}

# The text of one heredoc or block of a template, as Terraform renders its "$${".
block() { # block <template> <first line pattern> <last line pattern>
  sed -n "/$2/,/$3/p" "$repo/clouds/$1" | sed 's/\$\${/${/g'
}

# ---------- db install wrapper ----------
wrapper_of() { block "$1" "^cat >\/usr\/local\/bin\/mos-db-install.sh" '^chmod 0755 \/usr\/local\/bin\/mos-db-install.sh' | sed '1d;$d' | sed '$d'; }
templates="aws/terraform/cloud-init.appserv.sh.tftpl aws/terraform/cloud-init.appserv-direct.sh.tftpl
aws/terraform/region-cloud-init.dataserv.sh.tftpl gcp/terraform/cloud-init.appserv.sh.tftpl
gcp/terraform/region-cloud-init.dataserv.sh.tftpl azure/terraform/cloud-init.appserv.sh.tftpl
azure/terraform/region-cloud-init.dataserv.sh.tftpl"
wrapper_of aws/terraform/cloud-init.appserv.sh.tftpl >| "$tmp/wrapper.sh"
check "wrapper extracted" grep -q 'db install' "$tmp/wrapper.sh"
for t in $templates; do
  wrapper_of "$t" >| "$tmp/other.sh"
  check "wrapper text in $t" cmp -s "$tmp/wrapper.sh" "$tmp/other.sh"
  check "unit does not ignore the db install result in $t" sh -c "! grep -q '^ExecStartPre=-.*db' '$repo/clouds/$t'"
done

cat >| "$tmp/bin/svc" <<'EOF'
#!/bin/sh
n=$(($(cat "$STATE" 2>/dev/null || echo 0) + 1))
echo "$n" >| "$STATE"
case "$MODE" in
  fresh) exit 0 ;;
  installed) echo "Error: migrate: postgresql/admin already installed; use 'db migrate' to upgrade" >&2; exit 1 ;;
  broken) echo "Error: db: DB_URL not set" >&2; exit 1 ;;
  flaky) [ "$n" -ge 2 ] && exit 0; echo "Error: connection refused" >&2; exit 1 ;;
esac
EOF
chmod +x "$tmp/bin/svc"
run_wrapper() { # run_wrapper <mode>; sets rc, calls, out
  rm -f "$tmp/state"
  rc=0
  out="$(MODE="$1" STATE="$tmp/state" MOS_DB_INSTALL_TRIES=3 MOS_DB_INSTALL_DELAY=0 bash "$tmp/wrapper.sh" "$tmp/bin/svc" 2>&1)" || rc=$?
  calls="$(cat "$tmp/state")"
}
run_wrapper fresh;     check "fresh install" test "$rc:$calls" = 0:1
run_wrapper installed; check "installed schema is success" test "$rc:$calls" = 0:1
run_wrapper broken;    check "real error stops after the tries" test "$rc:$calls" = 1:3
check "real error is logged" grep -q 'DB_URL not set' <<<"$out"
run_wrapper flaky;     check "retry succeeds" test "$rc:$calls" = 0:2

# ---------- first-boot marker ----------
for t in cloud-init.appserv region-cloud-init.dataserv block-cloud-init.blockserv; do
  f="gcp/terraform/$t.sh.tftpl"
  { block "$f" '^MARKER=' '^\[ ! -e "\$MARKER" \]' | sed "s#^MARKER=.*#MARKER=$tmp/marker#"
    echo 'echo provisioned'
    grep '^touch "\$MARKER"$' "$repo/clouds/$f"; } >| "$tmp/boot.sh"
  rm -f "$tmp/marker"
  check "first boot provisions ($t)" test "$(bash "$tmp/boot.sh")" = provisioned
  check "next boot does nothing ($t)" test -z "$(bash "$tmp/boot.sh")"
  check "marker is the last line ($t)" test "$(tail -n 1 "$repo/clouds/$f")" = 'touch "$MARKER"'
done

# ---------- a second run keeps the certificate and the secret file ----------
f=gcp/terraform/cloud-init.appserv.sh.tftpl
{ echo 'openssl() { echo gen >>'"$tmp"'/gen; echo c >|'"$tmp"'/appserv-cert.pem; echo k >|'"$tmp"'/appserv-key.pem; }'
  block "$f" '^# A restart keeps the certificate' '^fi$'
  grep '^\[ -e /etc/mountos/appserv.secret.env \]' "$repo/clouds/$f"; } | sed "s#/etc/mountos/#$tmp/#g" >| "$tmp/keep.sh"
rm -f "$tmp/gen" "$tmp/appserv-cert.pem" "$tmp/appserv-key.pem" "$tmp/appserv.secret.env"
bash "$tmp/keep.sh"
echo SECRET >| "$tmp/appserv.secret.env"
bash "$tmp/keep.sh"
check "certificate made once" test "$(grep -c gen "$tmp/gen")" = 1
check "secret file kept" grep -q SECRET "$tmp/appserv.secret.env"

# ---------- download checksums ----------
block aws/terraform/cloud-init.admin.sh.tftpl '^verify_sum() {' '^}$' >| "$tmp/sum.sh"
echo payload >| "$tmp/file.bin"
tool=sha256sum
command -v sha256sum >/dev/null 2>&1 || { printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' >| "$tmp/bin/sha256sum"; chmod +x "$tmp/bin/sha256sum"; }
good="$(PATH="$PATH:$tmp/bin" $tool "$tmp/file.bin" | awk '{print $1}')"
verify() { echo "$1" >| "$tmp/sums.txt"; PATH="$PATH:$tmp/bin" bash -c "source '$tmp/sum.sh'; verify_sum '$tmp' file.bin '$tmp/sums.txt'" >/dev/null 2>&1; }
check "good checksum passes" verify "$good  file.bin"
verify "$(printf '0%.0s' $(seq 1 64))  file.bin" && { echo "FAIL: wrong checksum passed"; fail=1; }
verify "$good  other.bin" && { echo "FAIL: unlisted file passed"; fail=1; }

# ---------- seed helpers ----------
source "$here/secrets-lib.sh"
echo '{"a":"v","n":null,"e":""}' >| "$tmp/s.json"
check "present field" test "$(secret_field "$tmp/s.json" a)" = v
for bad in n e missing; do
  secret_field "$tmp/s.json" "$bad" >/dev/null 2>&1 && { echo "FAIL: field $bad accepted"; fail=1; }
done
check "warning stays out of the value" test "$(store_read x NotFound sh -c 'echo "{\"k\":1}"; echo warning >&2' 2>/dev/null)" = '{"k":1}'
check "not found is empty" test "$(store_read x NotFound sh -c 'echo NotFound >&2; exit 1')" = '{}'
store_read x NotFound sh -c 'echo AccessDenied >&2; exit 1' >/dev/null 2>&1 && { echo "FAIL: read error accepted"; fail=1; }

# ---------- seed scripts with a missing key write nothing ----------
cp "$here"/seed-vault.sh "$here"/region-seed.sh "$here"/secrets-lib.sh "$here"/check-key-form.sh "$tmp/seed/bootstrap/"
cat >| "$tmp/seed/answers.env" <<'EOF'
VAULT_PROVIDER=aws
AWS_REGION=r
ADMIN_DB_PROVIDER_VERSION=18
ADMIN_DB_URL=postgresql://u@h/d?sslmode=require
REGION_DB_URL=postgresql://u@h/d?sslmode=require
EOF
cat >| "$tmp/bin/aws" <<'EOF'
#!/bin/sh
case "$*" in
  *put-secret-value*|*create-secret*) cat >/dev/null; echo "$*" >>"$AWS_LOG" ;;
  *get-secret-value*service-verifiers*) echo '{"appserv":"k"}' ;;
  *get-secret-value*) echo ResourceNotFoundException >&2; exit 254 ;;
esac
EOF
chmod +x "$tmp/bin/aws"
seed() { # seed <script> <secrets file name> <json>; sets rc, writes
  rm -f "$tmp/aws.log"
  echo "$3" >| "$tmp/seed/$2"
  rc=0
  out="$(PATH="$tmp/bin:$PATH" AWS_LOG="$tmp/aws.log" bash "$tmp/seed/bootstrap/$1" 2>&1)" || rc=$?
  writes="$(cat "$tmp/aws.log" 2>/dev/null | grep -c .)"
}
pub="$(openssl rand 1312 | base64 | tr -d '\n')"
sign="mldsa44:$(openssl rand -base64 32 | tr -d '\n')"
hub_keys="$(jq -n --arg s "$sign" --arg p "$pub" '{appserv_signing:$s, appserv_verification:$p, admin_private:$s, admin_public:$p,
  dashboard_signing:$s, dashboard_verification:$p, provider2dashboard_verification:$p, dashboard_hmac:"h"}')"
region_keys="$(jq -n --arg s "$sign" --arg p "$pub" '{dataserv_signing:$s, dataserv_verification:$p, gcserv_signing:$s,
  gcserv_verification:$p, blockserv_signing:$s, blockserv_verification:$p, api_master:"m"}')"
seed seed-vault.sh secrets.local.json "$hub_keys"
check "hub seed succeeds" test "$rc" = 0
seed seed-vault.sh secrets.local.json "$(jq 'del(.dashboard_hmac)' <<<"$hub_keys")"
check "hub seed stops on a missing key" test "$rc:$writes" = 1:0
check "hub seed names the missing key" grep -q "missing 'dashboard_hmac'" <<<"$out"
seed region-seed.sh region-secrets.local.json "$region_keys"
check "region seed succeeds" test "$rc" = 0
seed region-seed.sh region-secrets.local.json "$(jq 'del(.api_master)' <<<"$region_keys")"
check "region seed stops on a missing key" test "$rc:$writes" = 1:0

# ---------- hub certificate (Azure) ----------
mkdir -p "$tmp/hub/bootstrap" "$tmp/etc"
cp "$here"/azure-hub-cert.sh "$here"/secrets-lib.sh "$tmp/hub/bootstrap/"
printf 'HUB_DOMAIN=hub.acme.test\nVAULT_AZURE_URL=https://kv.vault.azure.net/\n' >| "$tmp/hub/answers.env"
cat >| "$tmp/bin/az" <<'EOF'
#!/bin/sh
case "$*" in
  *"secret show"*) [ -f "$STORE" ] && cat "$STORE" || { echo SecretNotFound >&2; exit 3; } ;;
  *"secret set"*) while [ $# -gt 0 ]; do [ "$1" = --file ] && cat "$2" >|"$STORE"; shift; done; echo w >>"$STORE.log" ;;
esac
EOF
cat >| "$tmp/bin/curl" <<'EOF'
#!/bin/sh
case "$*" in
  *identity/oauth2*) echo '{"access_token":"t"}' ;;
  *) [ -f "$STORE" ] || exit 22; jq -n --rawfile v "$STORE" '{value:$v}' ;;
esac
EOF
chmod +x "$tmp/bin/az" "$tmp/bin/curl"
block azure/terraform/cloud-init.appserv.sh.tftpl "^cat >\/usr\/local\/bin\/mos-fetch-hub-tls.sh" '^chmod 0755 \/usr\/local\/bin\/mos-fetch-hub-tls.sh' |
  sed '1d;$d' | sed '$d' | sed "s#/etc/mountos/#$tmp/etc/#g" >| "$tmp/fetch.sh"
fetch() { PATH="$tmp/bin:$PATH" STORE="$tmp/tls.json" bash "$tmp/fetch.sh" https://kv/ s c >/dev/null 2>&1; }
fetch && { echo "FAIL: fetch without a secret and without files succeeded"; fail=1; }
cert_run() { PATH="$tmp/bin:$PATH" STORE="$tmp/tls.json" bash "$tmp/hub/bootstrap/azure-hub-cert.sh" 2>&1; }
out="$(cert_run)" && out2="$(cert_run)" || { echo "FAIL: certificate script"; fail=1; }
check "certificate stored once" test "$(grep -c . "$tmp/tls.json.log")" = 1
check "no private key in the output" sh -c '! printf %s "$0" | grep -q "PRIVATE KEY"' "$out $out2"
check "fetch installs the certificate" fetch
cp "$tmp/etc/appserv-key.pem" "$tmp/key.keep"

# A new CA replaces the local files only after the store has its certificate.
cp "$tmp/hub/hub-ca.local.key" "$tmp/ca.keep"
cp "$tmp/bin/az" "$tmp/az.keep"
sed 's/\*"secret set"\*).*;;$/*"secret set"*) exit 1 ;;/' "$tmp/az.keep" >| "$tmp/bin/az"
PATH="$tmp/bin:$PATH" STORE="$tmp/tls.json" bash "$tmp/hub/bootstrap/azure-hub-cert.sh" --new-ca >/dev/null 2>&1 && { echo "FAIL: failed store write accepted"; fail=1; }
check "failed store write keeps the CA key" cmp -s "$tmp/ca.keep" "$tmp/hub/hub-ca.local.key"
cat "$tmp/az.keep" >| "$tmp/bin/az"

# hub_domain of terraform.tfvars must equal HUB_DOMAIN.
mkdir -p "$tmp/hub/clouds/azure/terraform"
echo 'hub_domain = "other.acme.test" # c' >| "$tmp/hub/clouds/azure/terraform/terraform.tfvars"
cert_run >/dev/null && { echo "FAIL: different hub_domain accepted"; fail=1; }
echo 'hub_domain = "hub.acme.test" # c' >| "$tmp/hub/clouds/azure/terraform/terraform.tfvars"
check "equal hub_domain passes" sh -c 'PATH="$1/bin:$PATH" STORE="$1/tls.json" bash "$1/hub/bootstrap/azure-hub-cert.sh" >/dev/null 2>&1' _ "$tmp"
jq --arg k "$(openssl genrsa 2048 2>/dev/null)" '.key=$k' "$tmp/tls.json" >| "$tmp/bad.json"
cat "$tmp/bad.json" >| "$tmp/tls.json"
check "fetch keeps the present files" fetch
check "mismatched key is not installed" cmp -s "$tmp/key.keep" "$tmp/etc/appserv-key.pem"

[[ $fail -eq 0 ]] && echo "ok"
exit $fail
