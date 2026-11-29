#!/usr/bin/env bash
# Retries "terraform apply" while OCI reports no ARM capacity. Stops on any other error.
# Rotates fault domains and two free-tier-safe sizes, because capacity is tracked per fault domain.
set -euo pipefail

LOG=$(mktemp "${TMPDIR:-/tmp}/kenshoo-apply.XXXXXX")
trap 'rm -f "$LOG"' EXIT

DOMAINS=(FAULT-DOMAIN-1 FAULT-DOMAIN-2 FAULT-DOMAIN-3)
SIZES=("2 12" "1 6")
MAX_ATTEMPTS="${MAX_ATTEMPTS:-600}"

for i in $(seq 1 "$MAX_ATTEMPTS"); do
  fd="${DOMAINS[$(( (i - 1) % 3 ))]}"
  read -r cpu mem <<<"${SIZES[$(( ((i - 1) / 3) % 2 ))]}"
  echo "Attempt $i: $fd, $cpu OCPU / $mem GB"
  if terraform apply -auto-approve -var create_instance=true \
      -var "fault_domain=$fd" -var "instance_ocpus=$cpu" -var "instance_memory_gb=$mem" 2>&1 | tee "$LOG"; then
    echo "Done."
    exit 0
  fi
  if ! grep -qiE "out of host capacity|429-TooManyRequests" "$LOG"; then
    echo "Failed for a reason other than capacity. Stopping."
    exit 1
  fi
  echo "No capacity (or rate limited), retrying in 3 minutes."
  sleep 180
done
echo "Gave up after $MAX_ATTEMPTS attempts."
exit 1
