#!/usr/bin/env bash
set -euo pipefail

# Audits a VPC (or all non-default VPCs) for active resources.
# Useful before deletion — if every section shows (none), the VPC is safe to remove.
#
# Usage:
#   ./audit_vpc.sh                             # audit all non-default VPCs in all regions
#   ./audit_vpc.sh --region us-east-1          # audit all non-default VPCs in one region
#   ./audit_vpc.sh --region us-east-1 --vpc vpc-0abc123   # audit a specific VPC
#
# Environment variables:
#   AWS_PROFILE  - AWS profile to use (optional)

REGION=""
VPC_ID=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --region) REGION="$2"; shift 2 ;;
    --vpc)    VPC_ID="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

log()     { echo "$*"; }
header()  { echo ""; echo "══════════════════════════════════════════════════"; echo "  $*"; echo "══════════════════════════════════════════════════"; }
section() { echo ""; echo "  ── $* ──"; }
none()    { echo "  (none)"; }

audit_vpc() {
  local region=$1 vpc=$2

  header "VPC Audit: $vpc ($region)"

  section "EC2 Instances"
  result=$(aws ec2 describe-instances \
    --region "$region" \
    --filters "Name=vpc-id,Values=$vpc" "Name=instance-state-name,Values=running,stopped,stopping,pending" \
    --query 'Reservations[*].Instances[*].{ID:InstanceId,State:State.Name,Type:InstanceType,Name:Tags[?Key==`Name`]|[0].Value}' \
    --output table 2>/dev/null || true)
  [[ -n "$result" ]] && echo "$result" || none

  section "RDS Instances"
  result=$(aws rds describe-db-instances \
    --region "$region" \
    --query "DBInstances[?DBSubnetGroup.VpcId=='$vpc'].{ID:DBInstanceIdentifier,Status:DBInstanceStatus,Engine:Engine}" \
    --output table 2>/dev/null || true)
  [[ -n "$result" ]] && echo "$result" || none

  section "EKS Clusters"
  found_eks=false
  while IFS= read -r cluster; do
    [[ -z "$cluster" ]] && continue
    cluster_vpc=$(aws eks describe-cluster --region "$region" --name "$cluster" \
      --query 'cluster.resourcesVpcConfig.vpcId' --output text 2>/dev/null || echo "")
    if [[ "$cluster_vpc" == "$vpc" ]]; then
      echo "  $cluster"
      found_eks=true
    fi
  done < <(aws eks list-clusters --region "$region" --query 'clusters' --output text 2>/dev/null | tr '\t' '\n' || true)
  $found_eks || none

  section "Load Balancers (ALB/NLB)"
  result=$(aws elbv2 describe-load-balancers \
    --region "$region" \
    --query "LoadBalancers[?VpcId=='$vpc'].{Name:LoadBalancerName,State:State.Code,Type:Type}" \
    --output table 2>/dev/null || true)
  [[ -n "$result" ]] && echo "$result" || none

  section "Classic Load Balancers"
  result=$(aws elb describe-load-balancers \
    --region "$region" \
    --query "LoadBalancerDescriptions[?VPCId=='$vpc'].{Name:LoadBalancerName,DNS:DNSName}" \
    --output table 2>/dev/null || true)
  [[ -n "$result" ]] && echo "$result" || none

  section "NAT Gateways"
  result=$(aws ec2 describe-nat-gateways \
    --region "$region" \
    --filter "Name=vpc-id,Values=$vpc" "Name=state,Values=available,pending" \
    --query 'NatGateways[*].{ID:NatGatewayId,State:State,Subnet:SubnetId}' \
    --output table 2>/dev/null || true)
  [[ -n "$result" ]] && echo "$result" || none

  section "VPC Endpoints"
  result=$(aws ec2 describe-vpc-endpoints \
    --region "$region" \
    --filters "Name=vpc-id,Values=$vpc" "Name=vpc-endpoint-state,Values=available,pending" \
    --query 'VpcEndpoints[*].{ID:VpcEndpointId,Service:ServiceName,State:State}' \
    --output table 2>/dev/null || true)
  [[ -n "$result" ]] && echo "$result" || none

  section "Lambda Functions in VPC"
  result=$(aws lambda list-functions \
    --region "$region" \
    --query "Functions[?VpcConfig.VpcId=='$vpc'].{Name:FunctionName,Runtime:Runtime}" \
    --output table 2>/dev/null || true)
  [[ -n "$result" ]] && echo "$result" || none

  section "Active Network Interfaces (ENIs) — any here means something is still running"
  result=$(aws ec2 describe-network-interfaces \
    --region "$region" \
    --filters "Name=vpc-id,Values=$vpc" \
    --query 'NetworkInterfaces[*].{ID:NetworkInterfaceId,Status:Status,Description:Description,Type:InterfaceType}' \
    --output table 2>/dev/null || true)
  [[ -n "$result" ]] && echo "$result" || none

  section "VPC Flow Logs"
  result=$(aws ec2 describe-flow-logs \
    --region "$region" \
    --filter "Name=resource-id,Values=$vpc" \
    --query 'FlowLogs[*].{ID:FlowLogId,Status:FlowLogStatus,Destination:LogDestination}' \
    --output table 2>/dev/null || true)
  [[ -n "$result" ]] && echo "$result" || log "  Flow logs not enabled."

  echo ""
  echo "══════════════════════════════════════════════════"
  echo "  Audit complete for $vpc"
  echo "  If all sections above show (none), the VPC is empty and safe to delete."
  echo "  To delete: ./cleanup_vpc.sh --region $region --vpc $vpc"
  echo "══════════════════════════════════════════════════"
}

get_regions() {
  if [[ -n "$REGION" ]]; then
    echo "$REGION"
  else
    aws ec2 describe-regions --query 'Regions[*].RegionName' --output text | tr '\t' '\n'
  fi
}

while IFS= read -r region; do
  [[ -z "$region" ]] && continue

  if [[ -n "$VPC_ID" ]]; then
    audit_vpc "$region" "$VPC_ID"
  else
    # Discover all non-default VPCs in this region
    vpcs=$(aws ec2 describe-vpcs \
      --region "$region" \
      --filters "Name=isDefault,Values=false" \
      --query 'Vpcs[*].VpcId' \
      --output text 2>/dev/null | tr '\t' '\n' || true)

    [[ -z "$vpcs" ]] && continue

    while IFS= read -r vpc; do
      [[ -z "$vpc" ]] && continue
      audit_vpc "$region" "$vpc"
    done <<< "$vpcs"
  fi
done < <(get_regions)