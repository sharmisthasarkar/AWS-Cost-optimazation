#!/usr/bin/env bash
set -euo pipefail

# Scans all CloudWatch dashboards for references to log groups you're planning
# to convert to Infrequent Access. Widgets referencing IA log groups break if
# the group name changes — flag them so you can update the dashboards first.
#
# Usage:
#   ./audit_dashboard_log_refs.sh --region eu-north-1              # scan all log groups
#   ./audit_dashboard_log_refs.sh --region eu-north-1 --prefix /aws/eks  # filter by prefix
#   ./audit_dashboard_log_refs.sh --region eu-north-1 --also-check us-east-1  # extra regions for dashboards
#
# Note: CloudWatch dashboards are global-ish — some teams put them in us-east-1 even for
# resources in other regions. Use --also-check to scan additional dashboard regions.

REGION=""
PREFIX=""
EXTRA_DASHBOARD_REGIONS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --region)       REGION="$2"; shift 2 ;;
    --prefix)       PREFIX="$2"; shift 2 ;;
    --also-check)   EXTRA_DASHBOARD_REGIONS+=("$2"); shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

if [[ -z "$REGION" ]]; then
  echo "Usage: $0 --region <region> [--prefix /aws/eks] [--also-check us-east-1]"
  exit 1
fi

# ── Discover log groups to check ──────────────────────────────────────────────
echo "Fetching Standard-class log groups in $REGION${PREFIX:+ (prefix: $PREFIX)}..."

LOG_GROUPS=()
NEXT_TOKEN=""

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
    [[ -n "$lg" ]] && LOG_GROUPS+=("$lg")
  done <<< "$groups"

  [[ -z "$NEXT_TOKEN" ]] && break
done

echo "Found ${#LOG_GROUPS[@]} log group(s) to check against dashboards."

if [[ ${#LOG_GROUPS[@]} -eq 0 ]]; then
  echo "No log groups to check. Exiting."
  exit 0
fi

# ── Scan dashboards ────────────────────────────────────────────────────────────
check_dashboards() {
  local dash_region=$1

  DASHBOARDS=$(aws cloudwatch list-dashboards \
    --region "$dash_region" \
    --query 'DashboardEntries[*].DashboardName' \
    --output text 2>/dev/null | tr '\t' '\n' | grep -v '^$' || true)

  if [[ -z "$DASHBOARDS" ]]; then
    echo ""
    echo "  No CloudWatch dashboards found in $dash_region."
    return
  fi

  echo ""
  echo "══════════════════════════════════════════════════"
  echo "  Dashboards in $dash_region"
  echo "══════════════════════════════════════════════════"

  while IFS= read -r dashboard; do
    [[ -z "$dashboard" ]] && continue

    body=$(aws cloudwatch get-dashboard \
      --region "$dash_region" \
      --dashboard-name "$dashboard" \
      --query 'DashboardBody' \
      --output text 2>/dev/null || echo "")

    [[ -z "$body" ]] && continue

    found_refs=()
    for lg in "${LOG_GROUPS[@]}"; do
      if echo "$body" | grep -qF "$lg"; then
        found_refs+=("$lg")
      fi
    done

    if [[ ${#found_refs[@]} -gt 0 ]]; then
      echo ""
      echo "  Dashboard: $dashboard"
      for ref in "${found_refs[@]}"; do
        echo "    ⚠️  References: $ref"
      done
    fi
  done <<< "$DASHBOARDS"
}

DASHBOARD_REGIONS=("$REGION" "${EXTRA_DASHBOARD_REGIONS[@]}")

# Deduplicate
declare -A seen_regions
for r in "${DASHBOARD_REGIONS[@]}"; do
  if [[ -z "${seen_regions[$r]+x}" ]]; then
    seen_regions[$r]=1
    check_dashboards "$r"
  fi
done

echo ""
echo "══════════════════════════════════════════════════"
echo "  Audit complete."
echo "  Any ⚠️ above means that dashboard widget will stop working"
echo "  after the log group is deleted and recreated as IA class."
echo "  Update those dashboard widgets before running convert_log_groups_ia.sh."
echo "══════════════════════════════════════════════════"