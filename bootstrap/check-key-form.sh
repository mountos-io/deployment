#!/usr/bin/env bash
# Sourced by seed-vault.sh and region-seed.sh. check_key_form <secrets-file>
# stops the caller unless every signing/private key is "mldsa44:" + base64 of a
# 32-byte seed and every verification/public key is base64 of 1312 bytes.
# Values are never printed, only the field names.
check_key_form() {
  local file="$1" bad
  bad="$(set -o pipefail; jq -r '
    def bad(re): select((.value | type) != "string" or (.value | test(re) | not)) | .key;
    to_entries[] | (
      (select(.key | test("(_signing|_private)$")) | bad("^mldsa44:[A-Za-z0-9+/]{43}=$")),
      (select(.key | test("(_verification|_public)$")) | bad("^[A-Za-z0-9+/]{1750}==$"))
    )
  ' "$file" 2>/dev/null | sort -u | paste -sd, -)" || bad="unreadable"
  if [[ -n "$bad" ]]; then
    echo "$(basename "$file") holds keys that are not ML-DSA-44 ($bad). Move the file away and re-run to generate new keys." >&2
    return 1
  fi
}
