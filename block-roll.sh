#!/usr/bin/env bash
# Staged mountos.block rollout, one member at a time.
#
# WHY THIS EXISTS
# Block storage members form copysets of two. A plain `terraform apply` replaces
# every changed member in the SAME apply, so a template change (a version bump,
# an edit to the boot script) takes both members of a copyset down together and
# the storage stops serving.
#
# This applies the same configuration member by member. The next member starts
# only after the one before it is back, so both members of a copyset are never
# down at the same time.
#
# Each step targets every resource of one member: the VM and the resources that
# bind its disk and address to it. Terraform does not include dependents of a
# target by itself, and a new VM without them does not start.
#
# Terraform also applies what a target depends on. A step can therefore carry
# pending hub changes (on GCP the hub group, on AWS with appserv_direct_ip the
# hub instance). Read each plan before you accept it.
#
# AWS: before the first replacement of a member that was created without
# stop_instance_before_detaching on its disk attachment, stop its EC2 instance
# (stopping the service is not enough). Else the detach of the mounted cache
# disk can hang.
#
# USAGE
#   ./block-roll.sh                 # roll the changed members, asking at each step
#   ./block-roll.sh --dry-run       # show the plan of each member, change nothing
#   ./block-roll.sh --health-cmd 'CMD'
#                                   # CMD runs with the block volume id as $1 and
#                                   # exits 0 when that member serves again
#   ./block-roll.sh --wait 600      # seconds to allow a member to come back (default 300)
#   ./block-roll.sh --yes           # apply each plan without a question (needs --health-cmd
#                                   # to roll more than one member without a terminal)
#   CLOUD=gcp ./block-roll.sh       # pick the cloud, same as the Makefile
#
# With --health-cmd, each other member must also pass before a member is rolled.
# Without a terminal the script needs --yes, and without --health-cmd one run
# rolls one member and then exits with status 3. Safe to run again: a member
# that already matches the configuration is skipped.
#
# This script covers clouds/<cloud>/terraform, not clouds/azure/blockserv-only.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLOUD="${CLOUD:-$(sed -n 's/^CLOUD=\([a-zA-Z]*\).*$/\1/p' "$HERE/answers.env" 2>/dev/null || true)}"
CLOUD="${CLOUD:-aws}"
TF="$HERE/clouds/$CLOUD/terraform"

DRY_RUN=0
ASSUME_YES=0
WAIT_SECS=300
HEALTH_CMD=""
SETTLE_SECS="${SETTLE_SECS:-60}" # the hub can still list a destroyed member as healthy
POLL_SECS="${POLL_SECS:-10}"

usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --yes) ASSUME_YES=1; shift ;;
    --wait) [ $# -ge 2 ] || { echo "--wait needs a number of seconds" >&2; exit 2; }; WAIT_SECS="$2"; shift 2 ;;
    --health-cmd) [ $# -ge 2 ] || { echo "--health-cmd needs a command" >&2; exit 2; }; HEALTH_CMD="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

case "$WAIT_SECS" in
  ''|*[!0-9]*) echo "--wait needs a number of seconds, got: $WAIT_SECS" >&2; exit 2 ;;
esac

[ -d "$TF" ] || { echo "no terraform directory for CLOUD=$CLOUD at $TF" >&2; exit 1; }

# The members map key is the block_volume_id in all three clouds. COMPANIONS
# are the other resources of one member.
case "$CLOUD" in
  aws)
    RESOURCE="aws_instance.blockserv"
    COMPANIONS="aws_volume_attachment.blockserv_cache aws_eip_association.blockserv"
    ;;
  gcp)
    RESOURCE="google_compute_instance.blockserv"
    COMPANIONS="terraform_data.blockserv_boot"
    ;;
  azure)
    RESOURCE="azurerm_linux_virtual_machine.blockserv"
    COMPANIONS="azurerm_virtual_machine_data_disk_attachment.blockserv_cache"
    ;;
  *) echo "unsupported CLOUD=$CLOUD" >&2; exit 1 ;;
esac

echo "cloud:     $CLOUD"
echo "resource:  $RESOURCE"
echo "state dir: $TF"
echo

# Read the member addresses from state, so the roll covers what is deployed
# rather than what the tfvars say. A state error must stop the run: it does not
# mean that there are no members.
if ! STATE="$(terraform -chdir="$TF" state list)"; then
  echo "ERROR: 'terraform state list' failed in $TF. Nothing was rolled." >&2
  exit 1
fi

# A while-read loop rather than mapfile: macOS ships bash 3.2, where mapfile
# does not exist, and operators run this from their own machines.
MEMBERS=()
while IFS= read -r line; do
  [ -n "$line" ] && MEMBERS+=("$line")
done < <(printf '%s\n' "$STATE" | grep -E "^${RESOURCE}\[" || true)

if [ "${#MEMBERS[@]}" -eq 0 ]; then
  echo "No mountos.block members in state. Nothing to roll."
  echo "(block_enable is false, or the members have not been applied yet.)"
  exit 0
fi

echo "Found ${#MEMBERS[@]} member(s):"
printf '  %s\n' "${MEMBERS[@]}"
echo

if [ "${#MEMBERS[@]}" -eq 1 ]; then
  echo "WARNING: a single member has no redundancy, so this roll interrupts"
  echo "         service for that block storage."
  echo
fi

# A saved plan holds sensitive values: private folder, removed on exit.
umask 077
PLAN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/block-roll.XXXXXX")"
PLAN="$PLAN_DIR/member.tfplan"
trap 'rm -f "$PLAN"; rmdir "$PLAN_DIR" 2>/dev/null || true' EXIT

wait_healthy() {
  local id="$1" deadline
  deadline=$((SECONDS + WAIT_SECS))
  sleep "$SETTLE_SECS"
  while :; do
    bash -c "$HEALTH_CMD" block-roll "$id" && return 0
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep "$POLL_SECS"
  done
}

ROLLED=0
for i in "${!MEMBERS[@]}"; do
  m="${MEMBERS[$i]}"
  n=$((i + 1))
  key="${m#*\[\"}"
  key="${key%\"\]}"

  echo "=============================================================="
  echo "[$n/${#MEMBERS[@]}] $m"
  echo "=============================================================="

  targets=(-target="$m")
  for r in $COMPANIONS; do
    targets+=(-target="${r}[\"${key}\"]")
  done

  # -target limits the block members of each step to this one.
  rc=0
  terraform -chdir="$TF" plan -var-file=terraform.tfvars -detailed-exitcode -out="$PLAN" "${targets[@]}" || rc=$?
  case "$rc" in
    0) echo "No change for this member. Skipped."; echo; continue ;;
    2) ;;
    *) echo "ERROR: plan failed for $m. Stopping." >&2; exit 1 ;;
  esac

  if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] would apply the plan above, then wait for the member to return."
    echo
    continue
  fi

  if [ "$CLOUD" = "aws" ]; then
    echo "NOTE: on the first replacement of an older member, stop its EC2 instance before you continue (see --help)."
  fi

  # Without a terminal or a health command nothing can show that the member
  # rolled before this one is back.
  if [ "$ROLLED" -gt 0 ] && [ -z "$HEALTH_CMD" ] && [ ! -t 0 ]; then
    echo "One member was rolled and no health check is available. Stopping BEFORE this one."
    echo "Confirm that the rolled member serves again, then run this script again,"
    echo "or pass --health-cmd."
    exit 3
  fi

  if [ "$ASSUME_YES" -ne 1 ]; then
    [ -t 0 ] || { echo "ERROR: not a terminal. Pass --yes to apply without a question." >&2; exit 2; }
    answer=""
    read -r -p "Apply this plan? Type yes to continue: " answer || true
    [ "$answer" = "yes" ] || { echo "Stopped. $m was not changed."; exit 1; }
  fi

  # An earlier run can have left a member down. Do not take a second one.
  if [ -n "$HEALTH_CMD" ]; then
    for other in "${MEMBERS[@]}"; do
      [ "$other" != "$m" ] || continue
      id="${other#*\[\"}"
      id="${id%\"\]}"
      bash -c "$HEALTH_CMD" block-roll "$id" || {
        echo "ERROR: member $id is not healthy. $m was not changed." >&2
        exit 1
      }
    done
  fi

  terraform -chdir="$TF" apply "$PLAN"
  ROLLED=$((ROLLED + 1))

  echo
  echo "Member $key applied."
  if [ -n "$HEALTH_CMD" ]; then
    echo "Waiting for the health check (up to ${WAIT_SECS}s after ${SETTLE_SECS}s)."
    wait_healthy "$key" || {
      echo "ERROR: $key is not healthy. Stopping BEFORE the next member." >&2
      exit 1
    }
    echo "$key is healthy."
  elif [ -t 0 ] && [ "$n" -lt "${#MEMBERS[@]}" ]; then
    echo "Confirm that it serves again before the next one:"
    echo "  - the hub node list shows it healthy"
    echo "  - it has joined the other member of its copyset again"
    answer=""
    read -r -p "Type yes to roll the next member: " answer || true
    [ "$answer" = "yes" ] || { echo "Stopped. Run this script again to continue."; exit 3; }
  fi
  echo
done

echo
if [ "$DRY_RUN" -eq 1 ]; then
  echo "Dry run complete. Nothing was changed."
  exit 0
fi
echo "${ROLLED} member(s) rolled."
echo "Run a full 'make apply' afterwards: -target skips the rest of the graph, so"
echo "anything outside mountos.block can still differ from the configuration."
