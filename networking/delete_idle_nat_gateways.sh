#!/usr/bin/env bash
set -euo pipefail

# Finds and deletes NAT Gateways that have had zero outbound traffic in the last N days.
# NAT Gateways cost ~$32/month each regardless of usage. Idle ones are pure waste.
#
# How it works:
#   1. Lists all 'available' NAT Gateways across one or more regions.
#   2. Queries CloudWatch for BytesOutToDestination over the past IDLE_DAYS.
#   3. Flags any NAT Gateway with 0 bytes as idle.
#   4. In --execute mode: removes associated route table entries, then deletes.
#
# Usage:
#   ./delete_idle_nat_gateways.sh                                    # dry-run, all regions
#   ./delete_idle_nat_gateways.sh --regions eu-north-1,us-east-2    # dry-run, specific regions
#   ./delete_idle_nat_gateways.sh --idle-days 14                     # flag if idle for 14+ days
#   ./delete_idle_nat_gateways.sh --execute                          # delete idle gateways
#
# Environment variables:
#   AWS_PROFILE  - AWS profile to use (optional)
#   IDLE_DAYS    - Days of zero traffic to qualify as idle (default: 7)

DRY_RUN=true
REGIONS_ARG=""
IDLE_DAYS="${IDLE_DAYS:-7}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --execute)    DRY_RUN=false; shift ;;
    --regions)    REGIONS_ARG="$2"; shift 2 ;;
    --idle-days)  IDLE_DAYS="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

log()  { echo "[$(date -u +%H:%M:%S)] $*"; }
info() { log "INFO  $*"; }
warn() { log "WARN  $*"; }

if $DRY_RUN; then
  warn "DRY-RUN mode — no NAT Gateways will be deleted. Re-run with --execute to apply."
  echo ""
fi

info "Checking for NAT Gateways idle for $IDLE_DAYS+ days..."
echo ""

get_regions() {
  if [[ -n "$REGIONS_ARG" ]]; then
    echo "$REGIONS_ARG" | tr ',' '\n'
  else
    aws ec2 describe-regions \
      --query 'Regions[*].RegionName' \
      --output text | tr '\t' '\n'
  fi
}

# ISO-8601 timestamps for CloudWatch (IDLE_DAYS ago → now)
END_TIME=$(date -u +%Y-%m-%dT%H:%M:%SZ)
START_TIME=$(date -u -v-"${IDLE_DAYS}"d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || \
             date -u -d "${IDLE_DAYS} days ago" +%Y-%m-%dT%H:%M:%SZ)

cleanup_routes() {
  local region=$1 nat_id=$2

  local route_tables
  route_tables=$(aws ec2 describe-route-tables \
    --region "$region" \
    --filters "Name=route.nat-gateway-id,Values=$nat_id" \
    --query 'RouteTables[*].RouteTableId' \
    --output text 2>/dev/null | tr '\t' '\n' | grep -v '^$' || true)

  if [[ -z "$route_tables" ]]; then
    info "  No route table entries referencing $nat_id."
    return 0
  fi

  for rtb in $route_tables; do
    if $DRY_RUN; then
      info "  [DRY-RUN] Would remove 0.0.0.0/0 route from $rtb"
    else
      info "  Removing 0.0.0.0/0 route from $rtb..."
      aws ec2 delete-route \
        --region "$region" \
        --route-table-id "$rtb" \
        --destination-cidr-block "0.0.0.0/0" 2>/dev/null || \
        warn "  Could not remove route from $rtb (may already be gone)"
    fi
  done
}

FOUND=0
DELETED=0

while IFS= read -r region; do
  [[ -z "$region" ]] && continue

  nat_gateways=$(aws ec2 describe-nat-gateways \
    --region "$region" \
    --filter "Name=state,Values=available" \
    --query 'NatGateways[*].{ID:NatGatewayId,VPC:VpcId,Subnet:SubnetId,Name:Tags[?Key==`Name`]|[0].Value}' \
    --output json 2>/dev/null || echo "[]")

  count=$(echo "$nat_gateways" | python3 -c "import sys,json; print(len(json.load(sys.stdin)))" 2>/dev/null || echo 0)
  [[ "$count" -eq 0 ]] && continue

  info "[$region] Found $count available NAT Gateway(s) — checking traffic..."

  while IFS= read -r ng_json; do
    nat_id=$(echo "$ng_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['ID'])")
    nat_vpc=$(echo "$ng_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['VPC'])")
    nat_name=$(echo "$ng_json" | python3 -c "import sys,json; print(json.load(sys.stdin)['Name'] or '(no name)')")

    # Query bytes out over the idle window
    bytes_out=$(aws cloudwatch get-metric-statistics \
      --region "$region" \
      --namespace "AWS/NATGateway" \
      --metric-name "BytesOutToDestination" \
      --dimensions "Name=NatGatewayId,Value=$nat_id" \
      --start-time "$START_TIME" \
      --end-time "$END_TIME" \
      --period $(( IDLE_DAYS * 86400 )) \
      --statistics Sum \
      --query 'Datapoints[0].Sum' \
      --output text 2>/dev/null || echo "0")

    bytes_out="${bytes_out:-0}"
    [[ "$bytes_out" == "None" ]] && bytes_out=0
    bytes_out_int=$(printf "%.0f" "$bytes_out" 2>/dev/null || echo 0)

    if [[ "$bytes_out_int" -eq 0 ]]; then
      FOUND=$((FOUND + 1))
      warn "  IDLE: $nat_id | vpc: $nat_vpc | name: $nat_name | 0 bytes out in last ${IDLE_DAYS}d"

      cleanup_routes "$region" "$nat_id"

      if $DRY_RUN; then
        info "  [DRY-RUN] Would delete NAT Gateway $nat_id"
        DELETED=$((DELETED + 1))
      else
        aws ec2 delete-nat-gateway --region "$region" --nat-gateway-id "$nat_id"
        info "  Deleted $nat_id (takes a few minutes to fully propagate in AWS)"
        DELETED=$((DELETED + 1))
      fi
    else
      info "  ACTIVE: $nat_id | name: $nat_name | ${bytes_out_int} bytes out in last ${IDLE_DAYS}d"
    fi
  done < <(echo "$nat_gateways" | python3 -c "
import sys, json
for ng in json.load(sys.stdin):
    print(json.dumps(ng))
")
done < <(get_regions)

echo ""
echo "──────────────────────────────────────"
info "Done. Idle gateways found: $FOUND | Deleted (or would delete): $DELETED"
if $DRY_RUN; then
  warn "This was a DRY-RUN. Run with --execute to apply changes."
fi