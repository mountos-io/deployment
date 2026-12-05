#!/usr/bin/env bash
# Shell test for check_key_form. Fixtures hold random fake keys of the right shapes.
set -eu  # no pipefail: check_key_form must not depend on the caller
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$here/check-key-form.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

pub() { openssl rand -base64 "$1" | tr -d '\n'; }
mk() { # mk <file> <signing> <public>
  jq -n --arg s "$2" --arg p "$3" \
    '{appserv_signing:$s, appserv_verification:$p, admin_private:$s, admin_public:$p, dashboard_hmac:"x"}' >| "$1"
}
good_s="mldsa44:$(pub 32)"; good_p="$(openssl rand 1312 | base64 | tr -d '\n')"
ed_s="$(openssl rand 64 | base64 | tr -d '\n')"; ed_p="$(pub 32)"
fail=0
expect() { # expect <ok|bad> <label> <file>
  local rc=0 out; out="$(check_key_form "$3" 2>&1)" || rc=$?
  if [[ "$1" == ok && $rc -ne 0 ]] || [[ "$1" == bad && $rc -eq 0 ]]; then echo "FAIL: $2"; fail=1; fi
  if [[ "$1" == bad && "$out" != *"not ML-DSA-44"* ]]; then echo "FAIL: $2 message"; fail=1; fi
  if [[ "$out" == *"$good_s"* || "$out" == *"$ed_s"* || "$out" == *"$ed_p"* ]]; then echo "FAIL: $2 printed a value"; fail=1; fi
}
mk "$tmp/good.json" "$good_s" "$good_p";   expect ok  "valid ML-DSA-44 keys" "$tmp/good.json"
mk "$tmp/ed.json" "$ed_s" "$ed_p";         expect bad "untagged Ed25519 pair" "$tmp/ed.json"
mk "$tmp/s.json" "$ed_s" "$good_p";        expect bad "untagged private key" "$tmp/s.json"
mk "$tmp/p.json" "$good_s" "$ed_p";        expect bad "32-byte public key" "$tmp/p.json"
echo '{not json' >| "$tmp/junk.json";      expect bad "unreadable file" "$tmp/junk.json"
[[ $fail -eq 0 ]] && echo "ok"
exit $fail
