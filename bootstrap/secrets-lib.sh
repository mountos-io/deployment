#!/usr/bin/env bash
# Sourced by seed-vault.sh and region-seed.sh.

# secret_field <secrets-file> <field> prints a generated key. A missing, empty or
# non-string field fails, so the text "null" never reaches a store. Call it in a
# plain assignment on its own line: set -e does not see a failure inside an
# environment prefix (X="$(secret_field ...)" command).
secret_field() {
  jq -er --arg f "$2" '.[$f] | strings | select(length > 0)' "$1" 2>/dev/null || {
    echo "$(basename "$1") is missing '$2'. Move the file away and re-run to generate new keys." >&2
    return 1
  }
}

# store_read <name> <not-found pattern> <command...> prints the JSON object that
# the command reads from a store, or {} when the secret does not exist. stderr
# stays apart from the value, so a CLI warning cannot break the JSON. Each other
# failure stops the caller: a failure read as "absent" would overwrite a live
# secret.
store_read() {
  local name="$1" absent="$2" err out rc=0
  shift 2
  err="$(mktemp)" || return 1
  out="$("$@" 2>"$err")" || rc=$?
  if [[ $rc -eq 0 ]]; then
    if [[ -z "$out" ]] || ! jq -c . <<<"$out" 2>/dev/null; then
      echo "$name holds non-JSON content" >&2
      rc=1
    fi
  elif grep -qE -- "$absent" "$err"; then
    printf '{}'
    rc=0
  else
    echo "secret store read failed for $name: $(cat "$err")" >&2
  fi
  rm -f "$err"
  return "$rc"
}
