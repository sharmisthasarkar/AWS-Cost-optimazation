# aws-cost optimization

A collection of AWS cost cleanup scripts. Each script auto-discovers idle resources in your account — no hardcoded IDs needed. Every script defaults to **dry-run mode**, so you can safely see what it would do before it does anything.

Together these scripts found ~$2,000/month in waste during a recent audit.

---

## Prerequisites

- [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/install-cliv2.html) configured (`aws configure`)
- `python3` available in PATH (used for JSON parsing)
- IAM permissions appropriate to each script (read-only for audits, write for cleanup)

---

## Scripts

### `compute/`

#### `delete_unused_ebs.sh` — Unattached EBS Volumes

When you delete an EC2 instance without checking "Delete on Termination", the EBS volume stays and keeps billing you. This script auto-discovers all volumes in `available` state (not attached to any instance) across your regions.

```bash
# Dry-run: see what would be deleted across all regions
./compute/delete_unused_ebs.sh

# Scan specific regions only
./compute/delete_unused_ebs.sh --regions eu-north-1,us-east-2

# Apply: delete all unattached volumes
./compute/delete_unused_ebs.sh --execute

# Only flag volumes >= 20GB
MIN_SIZE_GB=20 ./compute/delete_unused_ebs.sh
```

---

#### `release_unused_eips.sh` — Unattached Elastic IPs

EIPs are free while attached to a running instance. The moment they're orphaned, AWS charges ~$3.60/month each. This script finds all unattached EIPs across your regions.

```bash
# Dry-run: see all unattached EIPs
./compute/release_unused_eips.sh

# Specific regions only
./compute/release_unused_eips.sh --regions eu-north-1,us-east-2

# Apply: release all unattached EIPs
./compute/release_unused_eips.sh --execute
```

---

### `networking/`

#### `audit_vpc.sh` — VPC Resource Audit

Scans a VPC (or all non-default VPCs) for active resources. Run this before deleting a VPC. If every section shows `(none)`, the VPC is empty and safe to remove.

```bash
# Audit all non-default VPCs across all regions
./networking/audit_vpc.sh

# Audit all non-default VPCs in one region
./networking/audit_vpc.sh --region us-east-1

# Audit a specific VPC
./networking/audit_vpc.sh --region us-east-1 --vpc vpc-0abc123456
```

Checks: EC2, RDS, EKS, ECS, Lambda, ALB/NLB, NAT Gateways, VPC Endpoints, ENIs, Flow Logs.

---

#### `cleanup_vpc.sh` — VPC + Security Group Cleanup

Deletes all non-default security groups in a VPC (clearing rules first to break cross-SG references), then deletes the VPC. **Run `audit_vpc.sh` first** to confirm the VPC is empty.

```bash
# Dry-run: see what would be deleted
./networking/cleanup_vpc.sh --region us-east-1 --vpc vpc-0abc123456

# Apply: delete security groups and VPC
./networking/cleanup_vpc.sh --region us-east-1 --vpc vpc-0abc123456 --execute
```

---

#### `delete_idle_nat_gateways.sh` — Idle NAT Gateways

NAT Gateways cost ~$32/month each, regardless of traffic. This script checks CloudWatch metrics and flags any NAT Gateway with zero outbound bytes over the past N days.

```bash
# Dry-run: find all NAT gateways idle for 7+ days (default)
./networking/delete_idle_nat_gateways.sh

# Custom idle threshold
./networking/delete_idle_nat_gateways.sh --idle-days 14

# Specific regions
./networking/delete_idle_nat_gateways.sh --regions eu-north-1,us-east-2

# Apply: delete idle NAT gateways
./networking/delete_idle_nat_gateways.sh --execute
```

---

### `logging/`

#### `convert_log_groups_ia.sh` — CloudWatch Log Groups → Infrequent Access

Standard CloudWatch log storage costs ~3× more than Infrequent Access. Most teams never touch this setting. This script auto-discovers all Standard-class log groups in a region and converts them to IA by delete + recreate (the only way AWS supports this migration).

> **Note:** IA log groups do not support metric filters or Contributor Insights. Check `audit_dashboard_log_refs.sh` first.

```bash
# Dry-run: see all Standard-class log groups in a region
./logging/convert_log_groups_ia.sh --region eu-north-1

# Filter by prefix (e.g. only EKS logs)
./logging/convert_log_groups_ia.sh --region eu-north-1 --prefix /aws/eks

# Apply: convert all Standard log groups to IA
./logging/convert_log_groups_ia.sh --region eu-north-1 --execute

# Archive specific groups to S3 before converting (for important logs you want to keep)
./logging/convert_log_groups_ia.sh \
  --region eu-north-1 \
  --archive-bucket my-backup-bucket \
  --archive-prefix cloudwatch-backup \
  --archive-groups "/aws/eks/prod/cluster,/aws/lambda/critical-fn" \
  --execute
```

---

#### `audit_dashboard_log_refs.sh` — Dashboard Reference Audit

Before converting log groups to IA, check if any CloudWatch dashboards reference them. Dashboard widgets that query a log group by name will break if that group is deleted and recreated.

```bash
# Scan all dashboards in a region for references to Standard log groups
./logging/audit_dashboard_log_refs.sh --region eu-north-1

# Filter log groups by prefix
./logging/audit_dashboard_log_refs.sh --region eu-north-1 --prefix /aws/eks

# Also check dashboards in us-east-1 (some teams put dashboards there globally)
./logging/audit_dashboard_log_refs.sh --region eu-north-1 --also-check us-east-1
```

---

### `storage/`

#### `audit_s3_ia.sh` — S3 Intelligent-Tiering Audit

Audits all S3 buckets and applies [S3 Intelligent-Tiering](https://aws.amazon.com/s3/storage-classes/intelligent-tiering/) lifecycle policies. Intelligent-Tiering automatically moves objects between Frequent and Infrequent access tiers based on actual usage — no access pattern prediction needed.

**Typical savings:** ~57% on infrequently accessed data vs Standard storage class.

```bash
# Dry-run: audit all buckets
./storage/audit_s3_ia.sh

# Audit a single bucket
./storage/audit_s3_ia.sh --bucket my-logs-bucket

# Skip specific buckets
./storage/audit_s3_ia.sh --skip-buckets prod-critical,active-uploads

# Only flag buckets >= 1GB
./storage/audit_s3_ia.sh --min-size-gb 1

# Apply: add Intelligent-Tiering lifecycle rule to all buckets missing one
./storage/audit_s3_ia.sh --execute
```

---

## Recommended order of operations

1. **Audit first, delete second.** Always run without `--execute` first.
2. For VPC cleanup: run `audit_vpc.sh` → verify empty → run `cleanup_vpc.sh --execute`.
3. For log group conversion: run `audit_dashboard_log_refs.sh` → fix any dashboard refs → run `convert_log_groups_ia.sh --execute`.
4. For NAT gateways: verify subnets served by the gateway are actually empty before deleting.

---

## IAM permissions required

| Script | Permissions needed |
|---|---|
| `delete_unused_ebs.sh` | `ec2:DescribeVolumes`, `ec2:DeleteVolume`, `ec2:DescribeRegions` |
| `release_unused_eips.sh` | `ec2:DescribeAddresses`, `ec2:ReleaseAddress`, `ec2:DescribeRegions` |
| `audit_vpc.sh` | `ec2:Describe*`, `eks:List*`, `eks:DescribeCluster`, `elbv2:Describe*`, `elb:Describe*`, `lambda:ListFunctions`, `rds:DescribeDBInstances` |
| `cleanup_vpc.sh` | `ec2:DescribeSecurityGroups`, `ec2:RevokeSecurityGroup*`, `ec2:DeleteSecurityGroup`, `ec2:DeleteVpc` |
| `delete_idle_nat_gateways.sh` | `ec2:DescribeNatGateways`, `ec2:DescribeRouteTables`, `ec2:DeleteRoute`, `ec2:DeleteNatGateway`, `cloudwatch:GetMetricStatistics` |
| `convert_log_groups_ia.sh` | `logs:DescribeLogGroups`, `logs:DeleteLogGroup`, `logs:CreateLogGroup`, `logs:PutRetentionPolicy`, `logs:CreateExportTask` (+ S3 permissions if using `--archive-bucket`) |
| `audit_dashboard_log_refs.sh` | `logs:DescribeLogGroups`, `cloudwatch:ListDashboards`, `cloudwatch:GetDashboard` |
| `audit_s3_ia.sh` | `s3:ListAllMyBuckets`, `s3:GetBucketLocation`, `s3:GetBucketLifecycleConfiguration`, `s3:PutBucketLifecycleConfiguration`, `s3:GetBucketVersioning`, `cloudwatch:GetMetricStatistics` |