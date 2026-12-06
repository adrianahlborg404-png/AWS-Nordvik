#!/bin/bash
# =============================================================
# andring.sh - Nordvik Fastigheter AB, hyresgastportal
# Byter admin-natet fran min IP (under arbetet) till Nordviks
# kontorsnat 198.51.100.0/24 (driftsattning), och visar FORST exakt
# vad som andras. AdminCidr anvands pa tva stallen:
#   <prefix>-iam   driftrollens trust policy och gruppens policy
#   <prefix>-webb  ALB-regeln som slapper in /wp-admin
#
#   bash andring.sh             # visa andringen (change sets), andrar inget
#   bash andring.sh --kor       # visa och genomfor
#   bash andring.sh --kor 31.208.29.95/32   # tillbaka till min IP
#
# Arbetsgang: andring i parametrar/Git -> change set -> granska -> kor.
# =============================================================
set -euo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"
cd "$(dirname "$0")"
# shellcheck source=../parametrar/nordvik.env
source "../parametrar/nordvik.env"

KOR=0; [ "${1:-}" = "--kor" ] && { KOR=1; shift; }
NYTT="${1:-$KONTORSNAT}"
NAMN="admin-nat-$(date +%Y%m%d-%H%M%S)"

for lager in iam webb; do
  STACK="$PREFIX-$lager"
  NU=$(aws cloudformation describe-stacks --stack-name "$STACK" \
    --query "Stacks[0].Parameters[?ParameterKey=='AdminCidr'].ParameterValue" --output text)
  echo "==> $STACK: AdminCidr $NU -> $NYTT"
  PARAMS=()
  for k in $(aws cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].Parameters[].ParameterKey' --output text); do
    if [ "$k" = AdminCidr ]; then PARAMS+=("ParameterKey=AdminCidr,ParameterValue=$NYTT")
    else PARAMS+=("ParameterKey=$k,UsePreviousValue=true"); fi
  done
  aws cloudformation create-change-set --stack-name "$STACK" --change-set-name "$NAMN" \
    --use-previous-template --parameters "${PARAMS[@]}" --capabilities CAPABILITY_NAMED_IAM >/dev/null
  if ! aws cloudformation wait change-set-create-complete --stack-name "$STACK" --change-set-name "$NAMN" 2>/dev/null; then
    echo "    $(aws cloudformation describe-change-set --stack-name "$STACK" --change-set-name "$NAMN" --query StatusReason --output text)"
    aws cloudformation delete-change-set --stack-name "$STACK" --change-set-name "$NAMN"
    continue
  fi
  aws cloudformation describe-change-set --stack-name "$STACK" --change-set-name "$NAMN" \
    --query 'Changes[].ResourceChange.{Atgard:Action,Resurs:LogicalResourceId,Typ:ResourceType,Ersatts:Replacement}' \
    --output table | sed 's/^/    /'
  if [ "$KOR" = 1 ]; then
    aws cloudformation execute-change-set --stack-name "$STACK" --change-set-name "$NAMN"
    aws cloudformation wait stack-update-complete --stack-name "$STACK"
    echo "    Genomfort: $(aws cloudformation describe-stacks --stack-name "$STACK" --query 'Stacks[0].StackStatus' --output text)"
  else
    aws cloudformation delete-change-set --stack-name "$STACK" --change-set-name "$NAMN"
    echo "    Bara visat. Kor med --kor for att genomfora."
  fi
done
[ "$KOR" = 1 ] && echo "Nu far bara $NYTT na /wp-admin och ta IT-driftens roll."
