#!/usr/bin/env bash
set -euo pipefail

# Finds and deletes unattached (available) EBS volumes across one or more regions.
# Volumes in 'available' state are not attached to any instance — pure waste.
#
# Usage:
#   ./delete_unused_ebs.sh                                    # dry-run, all enabled regions
#   ./delete_unused_ebs.sh --regions eu-north-1,us-east-2    # dry-run, specific regions
#   ./delete_unused_ebs.sh --execute                         # delete in all enabled regions
#   ./delete_unused_ebs.sh --regions us-east-2 --execute     # delete in specific region
#
# Environment variables:
#   AWS_PROFILE  - AWS profile to use (optional)
#   MIN_SIZE_GB  - Only flag volumes >= this size (default: 0, meaning all sizes)

DRY_RUN=true
REGIONS_ARG=""
MIN_SIZE_GB="${MIN_SIZE_GB:-0}"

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
  warn "DRY-RUN mode — no volumes will be deleted. Re-run with --execute to apply."
  echo ""
fi

# Resolve the list of regions to scan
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
FLAGGED=0
SKIPPED=0

while IFS= read -r region; do
  [[ -z "$region" ]] && continue

  volumes=$(aws ec2 describe-volumes \
    --region "$region" \
    --filters "Name=status,Values=available" \
    --query "Volumes[?Size >= \`$MIN_SIZE_GB\`].{ID:VolumeId,Size:Size,Type:VolumeType,AZ:AvailabilityZone,Created:CreateTime,Name:Tags[?Key=='Name']|[0].Value}" \
    --output json 2>/dev/null || echo "[]")

  count=$(echo "$volumes" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo 0)
  [[ "$count" -eq 0 ]] && continue

  info "[$region] Found $count unattached volume(s)"

  while IFS= read -r vol_json; do
    vol_id=$(echo "$vol_json" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['ID'])")
    vol_size=$(echo "$vol_json" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['Size'])")
    vol_type=$(echo "$vol_json" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['Type'])")
    vol_az=$(echo "$vol_json" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['AZ'])")
    vol_name=$(echo "$vol_json" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d['Name'] or '(no name)')")
    TOTAL=$((TOTAL + 1))

    info "  $vol_id | ${vol_size}GB $vol_type | $vol_az | name: $vol_name"

    if $DRY_RUN; then
      info "  [DRY-RUN] Would delete $vol_id"
      FLAGGED=$((FLAGGED + 1))
    else
      if aws ec2 delete-volume --region "$region" --volume-id "$vol_id" 2>/dev/null; then
        info "  Deleted $vol_id"
        FLAGGED=$((FLAGGED + 1))
      else
        warn "  Failed to delete $vol_id — it may have been re-attached. Skipping."
        SKIPPED=$((SKIPPED + 1))
      fi
    fi
  done < <(echo "$volumes" | python3 -c "
import sys, json
vols = json.load(sys.stdin)
for v in vols:
    print(json.dumps(v))
")
done < <(get_regions)

echo ""
echo "──────────────────────────────────────"
info "Done. Total: $TOTAL | Deleted (or would delete): $FLAGGED | Skipped: $SKIPPED"
if $DRY_RUN; then
  warn "This was a DRY-RUN. Run with --execute to apply changes."
fi