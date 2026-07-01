#!/usr/bin/env bash
set -euo pipefail

# Finds and releases unattached Elastic IPs across one or more regions.
# Unattached EIPs cost ~$3.60/month each. They stay around long after the
# EC2/NAT/LB they were attached to is deleted.
#
# Usage:
#   ./release_unused_eips.sh                                  # dry-run, all enabled regions
#   ./release_unused_eips.sh --regions eu-north-1,us-east-2  # dry-run, specific regions
#   ./release_unused_eips.sh --execute                        # release in all enabled regions
#   ./release_unused_eips.sh --regions us-east-1 --execute   # release in specific region
#
# Environment variables:
#   AWS_PROFILE  - AWS profile to use (optional)

DRY_RUN=true
REGIONS_ARG=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --execute) DRY_RUN=false; shift ;;
    --regions) REGIONS_ARG="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

log()  { echo "[$(date -u +%H:%M:%S)] $*"; }
info() { log "INFO  $*"; }
warn() { log "WARN  $*"; }

if $DRY_RUN; then
  warn "DRY-RUN mode — no EIPs will be released. Re-run with --execute to apply."
  echo ""
fi

get_regions() {
  if [[ -n "$REGIONS_ARG" ]]; then
    echo "$REGIONS_ARG" | tr ',' '\n'
  else
    aws ec2 describe-regions \
      --query 'Regions[*].RegionName' \
      --output text | tr '\t' '\n'
  fi
}

TOTAL=0
RELEASED=0
SKIPPED=0

while IFS= read -r region; do
  [[ -z "$region" ]] && continue

  # Find all EIPs with no AssociationId (unattached)
  eips=$(aws ec2 describe-addresses \
    --region "$region" \
    --query 'Addresses[?AssociationId==null].{AllocId:AllocationId,IP:PublicIp,Name:Tags[?Key==`Name`]|[0].Value}' \
    --output json 2>/dev/null || echo "[]")

  count=$(echo "$eips" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo 0)
  [[ "$count" -eq 0 ]] && continue

  info "[$region] Found $count unattached EIP(s)"

  while IFS= read -r eip_json; do
    alloc_id=$(echo "$eip_json" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['AllocId'])")
    public_ip=$(echo "$eip_json" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['IP'])")
    eip_name=$(echo "$eip_json" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['Name'] or '(no name)')")
    TOTAL=$((TOTAL + 1))

    info "  $alloc_id | $public_ip | name: $eip_name"

    # Re-verify association right before release (avoid race condition)
    association=$(aws ec2 describe-addresses \
      --region "$region" \
      --allocation-ids "$alloc_id" \
      --query 'Addresses[0].AssociationId' \
      --output text 2>/dev/null || echo "not-found")

    if [[ "$association" == "not-found" ]]; then
      warn "  $alloc_id no longer exists. Skipping."
      SKIPPED=$((SKIPPED + 1))
      continue
    fi

    if [[ "$association" != "None" && -n "$association" ]]; then
      warn "  $public_ip is now associated ($association). Skipping."
      SKIPPED=$((SKIPPED + 1))
      continue
    fi

    if $DRY_RUN; then
      info "  [DRY-RUN] Would release $public_ip ($alloc_id)"
      RELEASED=$((RELEASED + 1))
    else
      aws ec2 release-address --region "$region" --allocation-id "$alloc_id"
      info "  Released $public_ip ($alloc_id)"
      RELEASED=$((RELEASED + 1))
    fi
  done < <(echo "$eips" | python3 -c "
import sys, json
for e in json.load(sys.stdin):
    print(json.dumps(e))
")
done < <(get_regions)

echo ""
echo "──────────────────────────────────────"
info "Done. Total: $TOTAL | Released (or would release): $RELEASED | Skipped: $SKIPPED"
if $DRY_RUN; then
  warn "This was a DRY-RUN. Run with --execute to apply changes."
fi