#!/usr/bin/env bash
set -euo pipefail

# Deletes all non-default security groups (clearing rules first to break cross-SG references)
# then deletes the VPC itself. Run audit_vpc.sh first to confirm the VPC is empty.
#
# Usage:
#   ./cleanup_vpc.sh --region <region> --vpc <vpc-id>           # dry-run
#   ./cleanup_vpc.sh --region <region> --vpc <vpc-id> --execute # apply
#
# This script WILL NOT delete the VPC if any of the following are still present:
#   EC2 instances, subnets, route tables (non-main), internet gateways, NAT gateways,
#   VPC endpoints, load balancers. Run audit_vpc.sh to check first.

REGION=""
VPC_ID=""
DRY_RUN=true

while [[ $# -gt 0 ]]; do
  case "$1" in
    --region)  REGION="$2";  shift 2 ;;
    --vpc)     VPC_ID="$2";  shift 2 ;;
    --execute) DRY_RUN=false; shift ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

if [[ -z "$REGION" || -z "$VPC_ID" ]]; then
  echo "Usage: $0 --region <region> --vpc <vpc-id> [--execute]"
  exit 1
fi

log()  { echo "[$(date -u +%H:%M:%S)] $*"; }
info() { log "INFO  $*"; }
warn() { log "WARN  $*"; }
run()  {
  if $DRY_RUN; then
    info "  [DRY-RUN] $*"
  else
    eval "$*"
  fi
}

if $DRY_RUN; then
  warn "DRY-RUN mode — no changes will be made. Re-run with --execute to apply."
  echo ""
fi

info "Targeting VPC $VPC_ID in $REGION"
echo ""

# ── Security Groups ────────────────────────────────────────────────────────────
info "=== Security Groups ==="
SG_IDS=$(aws ec2 describe-security-groups \
  --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" \
  --query 'SecurityGroups[?GroupName!=`default`].GroupId' \
  --output text 2>/dev/null | tr '\t' '\n' || true)

if [[ -z "$SG_IDS" ]]; then
  info "No non-default security groups found."
else
  info "Clearing ingress/egress rules (required before deletion)..."
  while IFS= read -r sg; do
    [[ -z "$sg" ]] && continue
    info "  Clearing rules for $sg..."

    ingress=$(aws ec2 describe-security-groups \
      --region "$REGION" --group-ids "$sg" \
      --query 'SecurityGroups[0].IpPermissions' --output json 2>/dev/null || echo "[]")
    if [[ "$ingress" != "[]" && "$ingress" != "null" ]]; then
      run "aws ec2 revoke-security-group-ingress --region $REGION --group-id $sg --ip-permissions '$ingress'"
    fi

    egress=$(aws ec2 describe-security-groups \
      --region "$REGION" --group-ids "$sg" \
      --query 'SecurityGroups[0].IpPermissionsEgress' --output json 2>/dev/null || echo "[]")
    if [[ "$egress" != "[]" && "$egress" != "null" ]]; then
      run "aws ec2 revoke-security-group-egress --region $REGION --group-id $sg --ip-permissions '$egress'"
    fi
  done <<< "$SG_IDS"

  info "Deleting security groups..."
  while IFS= read -r sg; do
    [[ -z "$sg" ]] && continue
    info "  Deleting $sg..."
    run "aws ec2 delete-security-group --region $REGION --group-id $sg"
  done <<< "$SG_IDS"
fi
echo ""

# ── VPC ───────────────────────────────────────────────────────────────────────
info "=== VPC ==="
info "Deleting VPC $VPC_ID (auto-deletes main route table and default SG)..."
run "aws ec2 delete-vpc --region $REGION --vpc-id $VPC_ID"
if ! $DRY_RUN; then
  info "VPC $VPC_ID deleted successfully."
fi

echo ""
echo "──────────────────────────────────────"
info "Done."
if $DRY_RUN; then
  warn "This was a DRY-RUN. Run with --execute to apply changes."
fi