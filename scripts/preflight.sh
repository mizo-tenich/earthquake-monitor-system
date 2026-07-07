#!/usr/bin/env bash
#
# Pre-flight: verify the target account actually ALLOWS the services this deploy
# needs (region us-east-2). Catches SCP-locked sandboxes BEFORE a live demo, where
# IAM looks fine but an AWS Organizations Service Control Policy silently denies
# whole services (as happened with a realhandsonlabs sandbox).
#
#   ./scripts/preflight.sh <dev|prod>
#
# Uses the AWS profile from config/<env>.env. Read-only; changes nothing.
set -uo pipefail   # deliberately NOT -e: we want to run every probe

ENV="${1:-}"
[[ -z "$ENV" ]] && { echo "usage: $0 <dev|prod>"; exit 1; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="$ROOT/config/${ENV}.env"
[[ -f "$CONFIG" ]] || { echo "No config for env '$ENV' ($CONFIG)"; exit 1; }
# shellcheck disable=SC1090
source "$CONFIG"
export AWS_PROFILE="$AWS_PROFILE_NAME"
export AWS_DEFAULT_REGION="${AWS_REGION:-us-east-2}"

acct="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)" || {
  echo "Cannot authenticate with profile '$AWS_PROFILE_NAME'. Run: aws configure --profile $AWS_PROFILE_NAME" >&2; exit 1; }
echo "account=$acct  region=$AWS_DEFAULT_REGION  profile=$AWS_PROFILE_NAME"
echo "checking service permissions (SCP-aware)..."

fail=0
probe() {  # probe <label> <aws command...>
  local label="$1"; shift
  if "$@" >/dev/null 2>"/tmp/pf.$$"; then
    printf "  \033[0;32mOK\033[0m       %s\n" "$label"
  else
    fail=1
    printf "  \033[0;31mBLOCKED\033[0m  %-16s %s\n" "$label" \
      "$(grep -oE 'explicit deny in a service control policy|is not authorized to perform: [A-Za-z0-9:*-]+' "/tmp/pf.$$" | head -1)"
  fi
}

probe cloudformation  aws cloudformation list-stacks
probe ec2             aws ec2 describe-vpcs
probe iam             aws iam list-roles
probe ecr             aws ecr describe-repositories
probe s3              aws s3api list-buckets
probe rds             aws rds describe-db-instances
probe ecs             aws ecs list-clusters
probe lambda          aws lambda list-functions
probe elbv2           aws elbv2 describe-load-balancers
probe codebuild       aws codebuild list-projects
probe secretsmanager  aws secretsmanager list-secrets
probe sns             aws sns list-topics
probe events          aws events list-rules
probe acm             aws acm list-certificates
probe cloudwatch      aws cloudwatch describe-alarms
probe logs            aws logs describe-log-groups
rm -f "/tmp/pf.$$"

echo
if [[ $fail -eq 0 ]]; then
  echo "PREFLIGHT PASS - this account can run the full deploy."
else
  echo "PREFLIGHT FAIL - a service is blocked (likely an SCP). This account CANNOT run the deploy." >&2
  exit 2
fi
