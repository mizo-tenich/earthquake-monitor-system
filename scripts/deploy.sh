#!/usr/bin/env bash
#
# Earthquake Monitor - environment-aware, step-by-step deploy tool.
#
#   ./scripts/deploy.sh <env> <command>
#
# Builds run in AWS CodeBuild (no local Docker needed). Region: us-east-2.
# Credentials come from the AWS named profile set in config/<env>.env
# (AWS_PROFILE_NAME), e.g. earthquake-dev / earthquake-prod in ~/.aws/credentials.
set -euo pipefail

REGION="${AWS_REGION:-us-east-2}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD="$ROOT/build"; mkdir -p "$BUILD"

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }   # step banner
note() { printf '\033[1;33m%s\033[0m\n' "$*"; }          # manual action

usage() {
  cat <<'EOF'
Earthquake Monitor - environment-aware deploy tool

  ./scripts/deploy.sh <env> <command>

  env      dev | prod   (reads config/<env>.env; AWS profile = AWS_PROFILE_NAME)
  command:
    bootstrap  ECR + artifacts bucket + CodeBuild project
    build      build & push image + lambda zip (CodeBuild)
    cert       (prod/external) request ACM cert + print DNS validation record
    infra      package + deploy the nested application stacks
    dns        (prod/external) print the CNAME to add in the DEV zone
    backfill   load 30 days of history
    verify     curl health + feature endpoints
    status     show stack status + outputs
    destroy    delete app + build stacks (RDS keeps a final snapshot)
    all        dev happy-path: bootstrap + build + infra + backfill + verify
EOF
  exit "${1:-0}"
}

ENV="${1:-}"; CMD="${2:-}"
[[ -z "$ENV" || -z "$CMD" || "$ENV" == "help" ]] && usage 0
CONFIG="$ROOT/config/${ENV}.env"
[[ -f "$CONFIG" ]] || { echo "No config for env '$ENV' ($CONFIG)"; exit 1; }
# shellcheck disable=SC1090
source "$CONFIG"

for bin in aws zip; do command -v "$bin" >/dev/null || { echo "Missing tool: $bin" >&2; exit 1; }; done
export AWS_PROFILE="$AWS_PROFILE_NAME"
export AWS_DEFAULT_REGION="$REGION"

PROJECT="earthquake-monitor-${ENV}"
STACK="$PROJECT"
BUILD_STACK="${PROJECT}-build"

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)" || {
  echo "Cannot authenticate with profile '$AWS_PROFILE_NAME'." >&2
  echo "Configure it:  aws configure --profile $AWS_PROFILE_NAME" >&2; exit 1; }
BUCKET="${PROJECT}-artifacts-${ACCOUNT_ID}-${REGION}"

step "env=$ENV account=$ACCOUNT_ID project=$PROJECT domain=$DOMAIN_NAME dns=$DNS_MODE"

build_out() { aws cloudformation describe-stacks --stack-name "$BUILD_STACK" \
  --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text 2>/dev/null; }
app_out()   { aws cloudformation describe-stacks --stack-name "$STACK" \
  --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text 2>/dev/null; }

cmd_bootstrap() {
  step "bootstrap: ECR + artifacts bucket + CodeBuild"
  aws cloudformation deploy --template-file "$ROOT/templates/build.yaml" \
    --stack-name "$BUILD_STACK" --capabilities CAPABILITY_IAM \
    --parameter-overrides ProjectName="$PROJECT"
  aws cloudformation describe-stacks --stack-name "$BUILD_STACK" --query 'Stacks[0].Outputs' --output table
}

cmd_build() {
  step "build: image -> ECR, lambda -> S3 (CodeBuild)"
  local ecr proj tag bid status
  ecr="$(build_out EcrRepositoryUri)"; proj="$(build_out BuildProjectName)"
  [[ -z "$ecr" || "$ecr" == None ]] && { echo "Run 'bootstrap' first."; exit 1; }
  tag="$(date +%Y%m%d%H%M%S)"; echo "$tag" > "$BUILD/${ENV}.tag"
  rm -f "$BUILD/source.zip"
  (cd "$ROOT" && zip -qr "$BUILD/source.zip" app ingest buildspec.yml)
  aws s3 cp "$BUILD/source.zip" "s3://$BUCKET/source/source.zip" >/dev/null
  bid="$(aws codebuild start-build --project-name "$proj" \
    --environment-variables-override "name=IMAGE_TAG,value=$tag,type=PLAINTEXT" \
    --query 'build.id' --output text)"
  echo "build=$bid tag=$tag"
  while true; do
    status="$(aws codebuild batch-get-builds --ids "$bid" --query 'builds[0].buildStatus' --output text)"
    echo "  status=$status"; [[ "$status" == IN_PROGRESS ]] || break; sleep 10
  done
  [[ "$status" == SUCCEEDED ]] || { echo "CodeBuild $status"; exit 1; }
  echo "image: $ecr:$tag"
}

cmd_cert() {
  if [[ "$DNS_MODE" != external ]]; then
    note "env '$ENV' uses managed DNS; the cert is created automatically in 'infra'. Nothing to do."; return 0
  fi
  step "cert: ACM certificate for $DOMAIN_NAME (validated cross-account via the DEV zone)"
  local arn status rec_name rec_val
  arn="$(aws acm list-certificates --query "CertificateSummaryList[?DomainName=='$DOMAIN_NAME'].CertificateArn | [0]" --output text)"
  if [[ -z "$arn" || "$arn" == None ]]; then
    arn="$(aws acm request-certificate --domain-name "$DOMAIN_NAME" --validation-method DNS \
      --key-algorithm RSA_2048 --tags Key=Project,Value="$PROJECT" --query CertificateArn --output text)"
    echo "requested cert: $arn"; sleep 6
  else
    echo "reusing cert: $arn"
  fi
  echo "$arn" > "$BUILD/${ENV}.cert"
  status="$(aws acm describe-certificate --certificate-arn "$arn" --query 'Certificate.Status' --output text)"
  rec_name="$(aws acm describe-certificate --certificate-arn "$arn" --query 'Certificate.DomainValidationOptions[0].ResourceRecord.Name' --output text)"
  rec_val="$(aws acm describe-certificate --certificate-arn "$arn" --query 'Certificate.DomainValidationOptions[0].ResourceRecord.Value' --output text)"
  echo "cert status: $status"
  local vfile="$BUILD/${ENV}-cert-validation.json"
  cat > "$vfile" <<JSON
{"Changes":[{"Action":"UPSERT","ResourceRecordSet":{"Name":"$rec_name","Type":"CNAME","TTL":300,"ResourceRecords":[{"Value":"$rec_val"}]}}]}
JSON
  note "MANUAL STEP #1 - add the ACM validation CNAME in the DEV zone ($DEV_HOSTED_ZONE_ID):"
  note "  aws route53 change-resource-record-sets --profile ${DEV_PROFILE_NAME:-earthquake-dev} --hosted-zone-id $DEV_HOSTED_ZONE_ID --change-batch file://$vfile"
  note "  then wait until ISSUED (against THIS prod account):"
  note "  aws acm wait certificate-validated --certificate-arn $arn --profile $AWS_PROFILE_NAME --region $REGION"
}

resolve_dns_params() {   # sets HZ_OUT and CERT_OUT for the deploy
  if [[ "$DNS_MODE" == external ]]; then
    CERT_OUT="${CERT_ARN:-}"
    [[ -z "$CERT_OUT" && -f "$BUILD/${ENV}.cert" ]] && CERT_OUT="$(cat "$BUILD/${ENV}.cert")"
    [[ -z "$CERT_OUT" ]] && CERT_OUT="$(aws acm list-certificates --certificate-statuses ISSUED \
      --query "CertificateSummaryList[?DomainName=='$DOMAIN_NAME'].CertificateArn | [0]" --output text)"
    [[ -z "$CERT_OUT" || "$CERT_OUT" == None ]] && {
      echo "No ISSUED cert for $DOMAIN_NAME. Run 'cert', add the CNAME in DEV, wait for ISSUED, then retry." >&2; exit 1; }
    HZ_OUT=""
  else
    HZ_OUT="${HOSTED_ZONE_ID:-}"
    if [[ -z "$HZ_OUT" ]]; then
      local parent="${DOMAIN_NAME#*.}"
      HZ_OUT="$(aws route53 list-hosted-zones-by-name --dns-name "$parent" \
        --query "HostedZones[?Name=='${parent}.'].Id | [0]" --output text | sed 's#/hostedzone/##')"
    fi
    [[ -z "$HZ_OUT" || "$HZ_OUT" == None ]] && { echo "No hosted zone for $DOMAIN_NAME in account $ACCOUNT_ID." >&2; exit 1; }
    CERT_OUT=""
  fi
}

cmd_infra() {
  step "infra: package + deploy the nested application stacks"
  local tag ecr image lambda_key
  tag="$(cat "$BUILD/${ENV}.tag" 2>/dev/null || true)"
  [[ -z "$tag" ]] && { echo "No build tag; run 'build' first."; exit 1; }
  ecr="$(build_out EcrRepositoryUri)"
  image="$ecr:$tag"; lambda_key="lambda/ingest-$tag.zip"
  resolve_dns_params
  echo "image=$image dns_mode=$DNS_MODE hosted_zone='${HZ_OUT}' cert='${CERT_OUT}'"
  aws cloudformation package --template-file "$ROOT/templates/root.yaml" \
    --s3-bucket "$BUCKET" --s3-prefix cfn --output-template-file "$BUILD/packaged.yaml" >/dev/null
  aws cloudformation deploy --template-file "$BUILD/packaged.yaml" --stack-name "$STACK" \
    --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
    --parameter-overrides \
      ProjectName="$PROJECT" DomainName="$DOMAIN_NAME" DnsMode="$DNS_MODE" \
      HostedZoneId="$HZ_OUT" CertificateArn="$CERT_OUT" \
      ContainerImage="$image" LambdaCodeS3Bucket="$BUCKET" LambdaCodeS3Key="$lambda_key" \
      MultiAz="$MULTI_AZ" SingleNatGateway="$SINGLE_NAT" DesiredCount="$DESIRED_COUNT" \
      AlertEmail="${ALERT_EMAIL:-}"
  aws cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].Outputs' --output table
  if [[ "$DNS_MODE" == external ]]; then note "Next: ./scripts/deploy.sh $ENV dns   (then backfill, verify)"; fi
}

cmd_dns() {
  if [[ "$DNS_MODE" != external ]]; then
    note "managed DNS: the Route53 alias was created by the stack."
    app_out ApiUrl; return 0
  fi
  step "dns: point $DOMAIN_NAME at the prod ALB (record lives in the DEV zone)"
  local alb; alb="$(app_out LoadBalancerDnsName)"
  [[ -z "$alb" || "$alb" == None ]] && { echo "App stack not deployed yet (run 'infra')."; exit 1; }
  local dfile="$BUILD/${ENV}-app-dns.json"
  cat > "$dfile" <<JSON
{"Changes":[{"Action":"UPSERT","ResourceRecordSet":{"Name":"$DOMAIN_NAME","Type":"CNAME","TTL":60,"ResourceRecords":[{"Value":"$alb"}]}}]}
JSON
  note "MANUAL STEP #2 - point $DOMAIN_NAME at the prod ALB, in the DEV zone ($DEV_HOSTED_ZONE_ID):"
  note "  aws route53 change-resource-record-sets --profile ${DEV_PROFILE_NAME:-earthquake-dev} --hosted-zone-id $DEV_HOSTED_ZONE_ID --change-batch file://$dfile"
  note "verify:  dig +short $DOMAIN_NAME   &&   curl -s https://$DOMAIN_NAME/health/live"
}

cmd_backfill() {
  step "backfill: 30 days of history"
  # The 30-day backfill runs ~70-90s; raise the CLI read timeout above the CLI
  # default (60s) and the Lambda's own 120s timeout so the sync invoke returns.
  aws lambda invoke --function-name "${PROJECT}-ingest" --payload '{"backfill_days":30}' \
    --cli-read-timeout 180 --cli-connect-timeout 10 \
    --cli-binary-format raw-in-base64-out "$BUILD/${ENV}-backfill.json" --query 'StatusCode' --output text
  echo "result: $(cat "$BUILD/${ENV}-backfill.json")"
}

cmd_verify() {
  step "verify: https://$DOMAIN_NAME"
  curl -s -m 15 -o /dev/null -w "  /            -> HTTP %{http_code}\n" "https://$DOMAIN_NAME/" || true
  curl -s -m 15 -o /dev/null -w "  /health/live -> HTTP %{http_code}\n" "https://$DOMAIN_NAME/health/live" || true
  echo "  /health/ready:"; curl -s -m 15 "https://$DOMAIN_NAME/health/ready"; echo
  echo "  weekly-average:"; curl -s -m 15 "https://$DOMAIN_NAME/api/v1/quakes/weekly-average"; echo
}

cmd_status() {
  step "status ($ENV)"
  echo "app stack:   $(aws cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].StackStatus' --output text 2>&1)"
  echo "build stack: $(aws cloudformation describe-stacks --stack-name "$BUILD_STACK" --query 'Stacks[0].StackStatus' --output text 2>&1)"
  aws cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].Outputs' --output table 2>/dev/null || true
}

cmd_destroy() {
  step "destroy: $STACK + $BUILD_STACK (RDS keeps a final snapshot)"
  aws cloudformation delete-stack --stack-name "$STACK"
  aws cloudformation wait stack-delete-complete --stack-name "$STACK" 2>&1 || true
  aws s3 rm "s3://$BUCKET" --recursive 2>/dev/null || true
  aws cloudformation delete-stack --stack-name "$BUILD_STACK"
  aws cloudformation wait stack-delete-complete --stack-name "$BUILD_STACK" 2>&1 || true
  [[ "$DNS_MODE" == external ]] && note "Also remove the manual CNAME(s) in the DEV zone and the ACM cert if unused."
  echo "destroyed."
}

cmd_all() {
  cmd_bootstrap; cmd_build
  if [[ "$DNS_MODE" == external ]]; then
    cmd_cert
    note "external DNS: finish MANUAL STEP #1, wait for ISSUED, then run: infra, dns, backfill, verify"
    exit 0
  fi
  cmd_infra; cmd_backfill; cmd_verify
}

case "$CMD" in
  bootstrap) cmd_bootstrap ;;
  build)     cmd_build ;;
  cert)      cmd_cert ;;
  infra)     cmd_infra ;;
  dns)       cmd_dns ;;
  backfill)  cmd_backfill ;;
  verify)    cmd_verify ;;
  status)    cmd_status ;;
  destroy)   cmd_destroy ;;
  all)       cmd_all ;;
  *) echo "Unknown command: $CMD"; usage 1 ;;
esac
