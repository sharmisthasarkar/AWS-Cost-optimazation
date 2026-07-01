#!/usr/bin/env bash
set -euo pipefail

# Audits S3 buckets and optionally applies Intelligent-Tiering lifecycle policies.
#
# What it does:
#   1. Lists all buckets (or a named subset).
#   2. Shows each bucket's size, object count, storage class breakdown, and existing lifecycle rules.
#   3. In --execute mode: applies an S3 Intelligent-Tiering lifecycle rule so that all
#      objects transition automatically. AWS moves them between Frequent/Infrequent access
#      tiers without you having to predict access patterns.
#
# Why Intelligent-Tiering vs Standard-IA:
#   - Standard-IA charges per-retrieval; Intelligent-Tiering does not.
#   - Objects < 128KB are not cost-effective to tier — IT automatically exempts them.
#   - Ideal for buckets with unpredictable access (logs, backups, data lake).
#
# Cost savings example:
#   100GB in Standard = ~$2.30/month
#   100GB in IT (infrequent tier) = ~$0.99/month  (~57% less)
#
# Usage:
#   ./audit_s3_ia.sh                              # dry-run, audit all buckets
#   ./audit_s3_ia.sh --bucket my-bucket           # dry-run, one bucket
#   ./audit_s3_ia.sh --execute                    # apply IT policy to all buckets
#   ./audit_s3_ia.sh --bucket my-bucket --execute # apply IT policy to one bucket
#   ./audit_s3_ia.sh --skip-buckets a,b,c         # skip specific buckets
#   ./audit_s3_ia.sh --min-size-gb 1              # only flag buckets >= 1GB
#
# Environment variables:
#   AWS_PROFILE    - AWS profile to use (optional)

DRY_RUN=true
TARGET_BUCKET=""
SKIP_BUCKETS=""
MIN_SIZE_GB=0
RULE_ID="aws-janitor-intelligent-tiering"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --execute)       DRY_RUN=false; shift ;;
    --bucket)        TARGET_BUCKET="$2"; shift 2 ;;
    --skip-buckets)  SKIP_BUCKETS="$2"; shift 2 ;;
    --min-size-gb)   MIN_SIZE_GB="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

log()  { echo "[$(date -u +%H:%M:%S)] $*"; }
info() { log "INFO  $*"; }
warn() { log "WARN  $*"; }

if $DRY_RUN; then
  warn "DRY-RUN mode — no lifecycle policies will be applied. Re-run with --execute to apply."
  echo ""
fi

is_skipped() {
  local bucket=$1
  [[ -z "$SKIP_BUCKETS" ]] && return 1
  echo "$SKIP_BUCKETS" | tr ',' '\n' | grep -qxF "$bucket"
}

get_bucket_region() {
  local bucket=$1
  local loc
  loc=$(aws s3api get-bucket-location --bucket "$bucket" --query 'LocationConstraint' --output text 2>/dev/null || echo "us-east-1")
  # AWS returns "None" for us-east-1
  [[ "$loc" == "None" || -z "$loc" ]] && echo "us-east-1" || echo "$loc"
}

get_bucket_size_and_count() {
  local bucket=$1 region=$2
  # CloudWatch stores S3 metrics in us-east-1 regardless of bucket region
  local end_time start_time
  end_time=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  start_time=$(date -u -v-3d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "3 days ago" +%Y-%m-%dT%H:%M:%SZ)

  local size_bytes count
  size_bytes=$(aws cloudwatch get-metric-statistics \
    --region us-east-1 \
    --namespace "AWS/S3" \
    --metric-name "BucketSizeBytes" \
    --dimensions "Name=BucketName,Value=$bucket" "Name=StorageType,Value=StandardStorage" \
    --start-time "$start_time" \
    --end-time "$end_time" \
    --period 86400 \
    --statistics Average \
    --query 'sort_by(Datapoints, &Timestamp)[-1].Average' \
    --output text 2>/dev/null || echo "0")

  count=$(aws cloudwatch get-metric-statistics \
    --region us-east-1 \
    --namespace "AWS/S3" \
    --metric-name "NumberOfObjects" \
    --dimensions "Name=BucketName,Value=$bucket" "Name=StorageType,Value=AllStorageTypes" \
    --start-time "$start_time" \
    --end-time "$end_time" \
    --period 86400 \
    --statistics Average \
    --query 'sort_by(Datapoints, &Timestamp)[-1].Average' \
    --output text 2>/dev/null || echo "0")

  size_bytes="${size_bytes:-0}"
  count="${count:-0}"
  [[ "$size_bytes" == "None" ]] && size_bytes=0
  [[ "$count" == "None" ]] && count=0

  local size_gb
  size_gb=$(python3 -c "print(round(float('${size_bytes}') / (1024**3), 2))" 2>/dev/null || echo "0")
  echo "$size_gb $count"
}

has_it_policy() {
  local bucket=$1 region=$2
  aws s3api get-bucket-lifecycle-configuration \
    --region "$region" \
    --bucket "$bucket" \
    --query "Rules[?ID=='$RULE_ID'].ID" \
    --output text 2>/dev/null | grep -q "$RULE_ID"
}

apply_it_policy() {
  local bucket=$1 region=$2

  local policy
  policy=$(cat <<EOF
{
  "Rules": [
    {
      "ID": "$RULE_ID",
      "Status": "Enabled",
      "Filter": {},
      "Transitions": [
        {
          "Days": 0,
          "StorageClass": "INTELLIGENT_TIERING"
        }
      ]
    }
  ]
}
EOF
)

  if $DRY_RUN; then
    info "  [DRY-RUN] Would apply Intelligent-Tiering lifecycle rule to $bucket"
  else
    if aws s3api put-bucket-lifecycle-configuration \
        --region "$region" \
        --bucket "$bucket" \
        --lifecycle-configuration "$policy" 2>/dev/null; then
      info "  Applied Intelligent-Tiering lifecycle rule."
      info "  New objects transition immediately; existing objects transition as they are accessed."
    else
      warn "  Failed to apply lifecycle rule (check bucket permissions or region)."
    fi
  fi
}

# ── Main ───────────────────────────────────────────────────────────────────────
if [[ -n "$TARGET_BUCKET" ]]; then
  BUCKETS=("$TARGET_BUCKET")
else
  mapfile -t BUCKETS < <(aws s3api list-buckets --query 'Buckets[*].Name' --output text | tr '\t' '\n' | grep -v '^$' || true)
fi

info "Auditing ${#BUCKETS[@]} bucket(s)..."
echo ""

TOTAL=0
FLAGGED=0
ALREADY_TIERED=0
SKIPPED=0

for bucket in "${BUCKETS[@]}"; do
  [[ -z "$bucket" ]] && continue

  if is_skipped "$bucket"; then
    info "[$bucket] Skipping (in --skip-buckets list)"
    SKIPPED=$((SKIPPED + 1))
    continue
  fi

  TOTAL=$((TOTAL + 1))
  region=$(get_bucket_region "$bucket")

  # Size from CloudWatch metrics (sampled, not exact — enable S3 inventory for precise counts)
  read -r size_gb obj_count < <(get_bucket_size_and_count "$bucket" "$region")
  size_gb_int=$(python3 -c "print(int(float('$size_gb')))" 2>/dev/null || echo 0)

  # Check existing lifecycle
  existing_rules=$(aws s3api get-bucket-lifecycle-configuration \
    --region "$region" \
    --bucket "$bucket" \
    --query 'Rules[*].{ID:ID,Status:Status}' \
    --output text 2>/dev/null || echo "none")

  # Check versioning
  versioning=$(aws s3api get-bucket-versioning \
    --region "$region" \
    --bucket "$bucket" \
    --query 'Status' \
    --output text 2>/dev/null || echo "Disabled")

  info "[$bucket]"
  info "  Region: $region | Size: ~${size_gb}GB | Objects: ~${obj_count}"
  info "  Versioning: $versioning"

  if [[ "$existing_rules" == "none" || -z "$existing_rules" ]]; then
    info "  Lifecycle rules: none"
  else
    info "  Lifecycle rules: $existing_rules"
  fi

  if [[ "$size_gb_int" -lt "$MIN_SIZE_GB" ]]; then
    info "  Below --min-size-gb threshold (${MIN_SIZE_GB}GB). Skipping."
    SKIPPED=$((SKIPPED + 1))
    echo ""
    continue
  fi

  if has_it_policy "$bucket" "$region"; then
    info "  Intelligent-Tiering policy already applied. No action needed."
    ALREADY_TIERED=$((ALREADY_TIERED + 1))
  else
    warn "  No Intelligent-Tiering policy found — this bucket may be paying Standard rates."
    FLAGGED=$((FLAGGED + 1))
    apply_it_policy "$bucket" "$region"
  fi

  echo ""
done

echo "──────────────────────────────────────"
info "Done. Total: $TOTAL | Already tiered: $ALREADY_TIERED | Flagged: $FLAGGED | Skipped: $SKIPPED"
if $DRY_RUN && [[ $FLAGGED -gt 0 ]]; then
  warn "Run with --execute to apply Intelligent-Tiering policies to $FLAGGED bucket(s)."
fi