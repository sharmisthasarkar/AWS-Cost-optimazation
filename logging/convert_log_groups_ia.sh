#!/usr/bin/env bash
set -euo pipefail

# Converts CloudWatch Log Groups from Standard to Infrequent Access (IA) class.
# IA costs ~3× less than Standard for log groups you rarely query.
# Does NOT support live metric filters or contributor insights (they stop working on IA).
# Converts by deleting + recreating the group (AWS has no in-place class migration).
#
# Usage:
#   ./convert_log_groups_ia.sh --region eu-north-1                 # dry-run, all Standard groups
#   ./convert_log_groups_ia.sh --region eu-north-1 --prefix /aws/eks  # dry-run, filtered
#   ./convert_log_groups_ia.sh --region eu-north-1 --execute       # convert all
#
# Optional S3 archive before conversion (for groups you want to preserve):
#   ./convert_log_groups_ia.sh --region eu-north-1 \
#     --archive-bucket my-backup-bucket \
#     --archive-prefix cloudwatch-backup \
#     --archive-groups "/aws/eks/prod/cluster,/aws/lambda/critical-fn" \
#     --execute
#
# Environment variables:
#   AWS_PROFILE  - AWS profile to use (optional)

REGION=""
PREFIX=""
DRY_RUN=true
ARCHIVE_BUCKET=""
ARCHIVE_PREFIX="cloudwatch-backup"
ARCHIVE_GROUPS=""   # comma-separated log group names to export to S3 before converting

while [[ $# -gt 0 ]]; do
  case "$1" in
    --region)         REGION="$2"; shift 2 ;;
    --prefix)         PREFIX="$2"; shift 2 ;;
    --execute)        DRY_RUN=false; shift ;;
    --archive-bucket) ARCHIVE_BUCKET="$2"; shift 2 ;;
    --archive-prefix) ARCHIVE_PREFIX="$2"; shift 2 ;;
    --archive-groups) ARCHIVE_GROUPS="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

if [[ -z "$REGION" ]]; then
  echo "Usage: $0 --region <region> [--prefix /aws/eks] [--execute]"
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

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo "")

get_retention() {
  local lg=$1
  aws logs describe-log-groups \
    --region "$REGION" \
    --log-group-name-prefix "$lg" \
    --query "logGroups[?logGroupName=='$lg'].retentionInDays" \
    --output text 2>/dev/null || echo "None"
}

is_in_archive_list() {
  local lg=$1
  [[ -z "$ARCHIVE_GROUPS" ]] && return 1
  echo "$ARCHIVE_GROUPS" | tr ',' '\n' | grep -qxF "$lg"
}

export_to_s3() {
  local lg=$1
  local dest_prefix="${ARCHIVE_PREFIX}/$(echo "$lg" | sed 's|^/||; s|/|_|g')"

  info "  Exporting $lg to s3://$ARCHIVE_BUCKET/$dest_prefix ..."

  if [[ -z "$ACCOUNT_ID" ]]; then
    warn "  Could not determine account ID — skipping bucket policy setup."
  else
    aws s3api put-bucket-policy --bucket "$ARCHIVE_BUCKET" --policy "{
      \"Version\": \"2012-10-17\",
      \"Statement\": [
        {
          \"Effect\": \"Allow\",
          \"Principal\": {\"Service\": \"logs.${REGION}.amazonaws.com\"},
          \"Action\": \"s3:GetBucketAcl\",
          \"Resource\": \"arn:aws:s3:::${ARCHIVE_BUCKET}\",
          \"Condition\": {\"StringEquals\": {\"aws:SourceAccount\": \"${ACCOUNT_ID}\"}}
        },
        {
          \"Effect\": \"Allow\",
          \"Principal\": {\"Service\": \"logs.${REGION}.amazonaws.com\"},
          \"Action\": \"s3:PutObject\",
          \"Resource\": \"arn:aws:s3:::${ARCHIVE_BUCKET}/${ARCHIVE_PREFIX}/*\",
          \"Condition\": {
            \"StringEquals\": {
              \"s3:x-amz-acl\": \"bucket-owner-full-control\",
              \"aws:SourceAccount\": \"${ACCOUNT_ID}\"
            }
          }
        }
      ]
    }" 2>/dev/null || warn "  Could not update bucket policy — export may fail if policy is missing."
  fi

  TASK_ID=$(aws logs create-export-task \
    --region "$REGION" \
    --log-group-name "$lg" \
    --from 0 \
    --to "$(date +%s000)" \
    --destination "$ARCHIVE_BUCKET" \
    --destination-prefix "$dest_prefix" \
    --query 'taskId' \
    --output text)

  info "  Export task: $TASK_ID — waiting for completion (polls every 30s)..."
  while true; do
    STATUS=$(aws logs describe-export-tasks \
      --region "$REGION" \
      --task-id "$TASK_ID" \
      --query 'exportTasks[0].status.code' \
      --output text)
    info "  Status: $STATUS"
    if [[ "$STATUS" == "COMPLETED" ]]; then
      info "  Export complete. Logs at s3://$ARCHIVE_BUCKET/$dest_prefix"
      break
    elif [[ "$STATUS" == "FAILED" || "$STATUS" == "CANCELLED" ]]; then
      warn "  Export $STATUS. Check task $TASK_ID manually. Aborting conversion for this group."
      return 1
    fi
    sleep 30
  done
}

convert_to_ia() {
  local lg=$1 retention=$2
  local max_attempts=5 attempt=0 success=false

  if ! $DRY_RUN; then
    local class
    class=$(aws logs describe-log-groups \
      --region "$REGION" \
      --log-group-name-prefix "$lg" \
      --query "logGroups[?logGroupName=='$lg'].logGroupClass" \
      --output text 2>/dev/null || echo "")
    if [[ -z "$class" ]]; then
      info "  Does not exist — skipping."
      return 0
    fi
    if [[ "$class" == "INFREQUENT_ACCESS" ]]; then
      info "  Already INFREQUENT_ACCESS — skipping."
      return 0
    fi
  fi

  while [[ $attempt -lt $max_attempts ]]; do
    attempt=$((attempt + 1))
    info "  Deleting $lg (attempt $attempt)..."
    run "aws logs delete-log-group --region $REGION --log-group-name '$lg'"

    info "  Recreating $lg as INFREQUENT_ACCESS..."
    if $DRY_RUN; then
      run "aws logs create-log-group --region $REGION --log-group-name '$lg' --log-group-class INFREQUENT_ACCESS"
      success=true
      break
    fi

    if aws logs create-log-group \
        --region "$REGION" \
        --log-group-name "$lg" \
        --log-group-class INFREQUENT_ACCESS 2>/dev/null; then
      info "  Created as INFREQUENT_ACCESS."
      success=true
      break
    else
      warn "  Another service recreated the log group before us. Retrying..."
    fi
  done

  if ! $success; then
    warn "  Could not convert $lg after $max_attempts attempts."
    warn "  If this is an EKS control plane log group, temporarily disable EKS logging, convert, then re-enable."
    return 0
  fi

  if [[ "$retention" != "None" && "$retention" != "" ]]; then
    info "  Restoring retention: $retention days..."
    run "aws logs put-retention-policy --region $REGION --log-group-name '$lg' --retention-in-days $retention"
  fi
}

# ── Discover all Standard-class log groups ─────────────────────────────────────
info "=== Scanning for Standard-class log groups in $REGION${PREFIX:+ (prefix: $PREFIX)} ==="

NEXT_TOKEN=""
STANDARD_GROUPS=()

while true; do
  if [[ -n "$PREFIX" ]]; then
    response=$(aws logs describe-log-groups \
      --region "$REGION" \
      --log-group-name-prefix "$PREFIX" \
      ${NEXT_TOKEN:+--starting-token "$NEXT_TOKEN"} \
      --query '{groups: logGroups[?logGroupClass!=`INFREQUENT_ACCESS`].logGroupName, next: nextToken}' \
      --output json 2>/dev/null || echo '{"groups":[],"next":""}')
  else
    response=$(aws logs describe-log-groups \
      --region "$REGION" \
      ${NEXT_TOKEN:+--starting-token "$NEXT_TOKEN"} \
      --query '{groups: logGroups[?logGroupClass!=`INFREQUENT_ACCESS`].logGroupName, next: nextToken}' \
      --output json 2>/dev/null || echo '{"groups":[],"next":""}')
  fi

  groups=$(echo "$response" | python3 -c "import sys,json; d=json.load(sys.stdin); [print(g) for g in (d.get('groups') or [])]" 2>/dev/null || true)
  NEXT_TOKEN=$(echo "$response" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('next') or '')" 2>/dev/null || true)

  while IFS= read -r lg; do
    [[ -n "$lg" ]] && STANDARD_GROUPS+=("$lg")
  done <<< "$groups"

  [[ -z "$NEXT_TOKEN" ]] && break
done

info "Found ${#STANDARD_GROUPS[@]} Standard-class log group(s) to convert."
echo ""

CONVERTED=0
SKIPPED=0

for lg in "${STANDARD_GROUPS[@]}"; do
  info "Processing $lg..."

  if is_in_archive_list "$lg"; then
    if [[ -n "$ARCHIVE_BUCKET" ]]; then
      if $DRY_RUN; then
        info "  [DRY-RUN] Would export to s3://$ARCHIVE_BUCKET/$ARCHIVE_PREFIX before converting"
      else
        export_to_s3 "$lg" || { SKIPPED=$((SKIPPED + 1)); echo ""; continue; }
      fi
    else
      warn "  $lg is in --archive-groups but --archive-bucket is not set. Skipping."
      SKIPPED=$((SKIPPED + 1))
      echo ""
      continue
    fi
  fi

  RETENTION=$(get_retention "$lg")
  convert_to_ia "$lg" "$RETENTION"
  CONVERTED=$((CONVERTED + 1))
  echo ""
done

echo "──────────────────────────────────────"
info "Done. Converted (or would convert): $CONVERTED | Skipped: $SKIPPED"
if $DRY_RUN; then
  warn "This was a DRY-RUN. Run with --execute to apply changes."
fi