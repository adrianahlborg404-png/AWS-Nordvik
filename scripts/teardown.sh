#!/bin/bash
# =============================================================
# teardown.sh - Nordvik Fastigheter AB, hyresgastportal
# River hela miljon i omvand ordning:
#   overvakning -> webb -> iam -> data -> natverk, sist budgeten i us-east-1
# Backup-bucketen ar versionerad: alla versioner och borttagnings-
# markeringar tas bort forst, annars gar bucketen inte att radera.
#
#   bash teardown.sh
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"
cd "$(dirname "$0")" || exit 1
# shellcheck source=../parametrar/nordvik.env
source "../parametrar/nordvik.env"

tom_bucket() {
  local b="$1" sida
  aws s3api head-bucket --bucket "$b" 2>/dev/null || { echo "    $b finns inte"; return; }
  while :; do
    sida=$(aws s3api list-object-versions --bucket "$b" --max-items 500 --output json \
      | jq -c '[(.Versions // [])[], (.DeleteMarkers // [])[] | {Key, VersionId}]')
    [ "$(jq 'length' <<<"$sida")" -eq 0 ] && break
    aws s3api delete-objects --bucket "$b" --delete "$(jq -c '{Objects: ., Quiet: true}' <<<"$sida")" >/dev/null
  done
  echo "    $b tomd (alla versioner)"
}

for lager in overvakning webb iam data natverk; do
  STACK="$PREFIX-$lager"
  echo "==> $STACK"
  if ! aws cloudformation describe-stacks --stack-name "$STACK" >/dev/null 2>&1; then
    echo "    finns inte"; continue
  fi
  [ "$lager" = data ] && tom_bucket "$BACKUP_BUCKET"
  aws cloudformation delete-stack --stack-name "$STACK"
  if aws cloudformation wait stack-delete-complete --stack-name "$STACK"; then
    echo "    borttagen"
  else
    echo "    FEL: aws cloudformation describe-stack-events --stack-name $STACK"; exit 1
  fi
done

echo "==> $PREFIX-budget (us-east-1)"
if aws cloudformation describe-stacks --region us-east-1 --stack-name "$PREFIX-budget" >/dev/null 2>&1; then
  aws cloudformation delete-stack --region us-east-1 --stack-name "$PREFIX-budget"
  aws cloudformation wait stack-delete-complete --region us-east-1 --stack-name "$PREFIX-budget" && echo "    borttagen"
else
  echo "    finns inte"
fi

echo ""
echo "==> Kvar i kontot med prefixet $PREFIX:"
echo "    stackar:   $(aws cloudformation list-stacks --stack-status-filter CREATE_COMPLETE UPDATE_COMPLETE \
  --query "length(StackSummaries[?starts_with(StackName,'$PREFIX-')])" --output text)"
echo "    instanser: $(aws ec2 describe-instances --filters "Name=tag:Name,Values=$PREFIX-*" \
  "Name=instance-state-name,Values=pending,running,stopping,stopped" --query 'length(Reservations[])' --output text)"
echo "    databaser: $(aws rds describe-db-instances --query "length(DBInstances[?starts_with(DBInstanceIdentifier,'$PREFIX')])" --output text)"
echo "    Klart. Inget i miljon kostar langre."
