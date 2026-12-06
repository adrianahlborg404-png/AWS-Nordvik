#!/bin/bash
# =============================================================
# deploy.sh - Nordvik Fastigheter AB, hyresgastportal
# Bygger hela miljon fran repot, fem stackar i ordning:
#   1. <prefix>-natverk      VPC, subnat i tva zoner, NACL, SG, S3-endpoint, flow logs
#   2. <prefix>-data         RDS Multi-AZ, EFS, Secrets Manager, S3-backup
#   3. <prefix>-iam          roller och grupper: IT-drift, konsult, servrar
#   4. <prefix>-webb         ALB, Auto Scaling, launch template, skalning
#   5. <prefix>-overvakning  CloudWatch-agent, loggar, larm, dashboard, canary
#   6. <prefix>-budget       manadsbudget med larm (us-east-1, AWS Budgets ar globalt)
#
#   bash deploy.sh <DIN-IP>          # under arbetet: din IP far administrera
#   bash deploy.sh kontor            # driftsattning: Nordviks kontorsnat
#   FELSOK=1 bash deploy.sh <IP>     # ingen rollback vid fel
#
# Samma kommando uppdaterar en befintlig miljo. Forsta gangen tar det
# 25-35 minuter (RDS Multi-AZ tar langst tid).
# =============================================================
set -euo pipefail
export AWS_DEFAULT_REGION="eu-north-1"   # all data i Sverige
export TZ="Europe/Stockholm"
cd "$(dirname "$0")"

# shellcheck source=../parametrar/nordvik.env
source "../parametrar/nordvik.env"
MALLAR="../cloudformation"
TAGGAR=(Projekt=nordvik-portal "Miljo=$PREFIX" Agare=it-drift)
ROLLBACK=()
[ "${FELSOK:-0}" = 1 ] && ROLLBACK=(--disable-rollback)

stada() {  # vantar ut en stack som fortfarande bygger (t.ex. efter att CloudShell kopplats ifran)
           # och tar bort en som misslyckades forsta gangen (ROLLBACK_COMPLETE) fore nytt forsok
  local s r="${REGION:-$AWS_DEFAULT_REGION}"
  status() { aws cloudformation describe-stacks --region "$r" --stack-name "$1" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true; }
  s=$(status "$1")
  if [[ "$s" == *_IN_PROGRESS ]]; then
    echo "    $1 haller redan pa ($s), vantar tills den ar klar"
    while [[ "$s" == *_IN_PROGRESS ]]; do sleep 30; s=$(status "$1"); printf '.'; done
    echo " $s"
  fi
  if [ "$s" = ROLLBACK_COMPLETE ]; then
    echo "    $1 misslyckades forra gangen (ROLLBACK_COMPLETE), tar bort den forst"
    aws cloudformation delete-stack --region "$r" --stack-name "$1"
    aws cloudformation wait stack-delete-complete --region "$r" --stack-name "$1"
  fi
}
stack() {  # lager parametrar...   (REGION=us-east-1 stack ... for budgeten)
  local lager="$1"; shift
  stada "$PREFIX-$lager"
  aws cloudformation deploy "${ROLLBACK[@]}" --region "${REGION:-$AWS_DEFAULT_REGION}" \
    --stack-name "$PREFIX-$lager" \
    --template-file "$MALLAR/$lager.yaml" \
    --parameter-overrides "Prefix=$PREFIX" "$@" \
    --capabilities CAPABILITY_NAMED_IAM \
    --tags "${TAGGAR[@]}" \
    --no-fail-on-empty-changeset
}
ut() { aws cloudformation describe-stacks --stack-name "$PREFIX-$1" \
  --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text; }

echo "==> 1/8 Validerar mallarna"
for lager in natverk data iam webb overvakning budget; do
  R="$AWS_DEFAULT_REGION"; [ "$lager" = budget ] && R=us-east-1   # Budgets-typen finns inte i eu-north-1
  aws cloudformation validate-template --region "$R" --template-body "file://$MALLAR/$lager.yaml" >/dev/null
  echo "    $lager.yaml OK ($R)"
done

echo "==> 2/8 Admin-natet (far na /wp-admin och ta IT-driftens roll)"
NUVARANDE=$(aws cloudformation describe-stacks --stack-name "$PREFIX-webb" \
  --query "Stacks[0].Parameters[?ParameterKey=='AdminCidr'].ParameterValue" --output text 2>/dev/null || true)
case "${1:-}" in
  kontor)  ADMIN_CIDR="$KONTORSNAT";  KALLA="Nordviks kontorsnat" ;;
  "")      if [[ "$NUVARANDE" =~ / ]]; then ADMIN_CIDR="$NUVARANDE"; KALLA="samma som forut"
           else echo "    Ange din IP: bash deploy.sh <DIN-IP>  (se https://checkip.amazonaws.com)"; exit 1; fi ;;
  */*)     ADMIN_CIDR="$1";             KALLA="angivet nat" ;;
  *)       ADMIN_CIDR="$1/32";          KALLA="din IP" ;;
esac
[[ "$ADMIN_CIDR" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || { echo "    Ogiltigt: $ADMIN_CIDR"; exit 1; }
echo "    $ADMIN_CIDR ($KALLA)"

echo "==> 3/8 Natverk: $PREFIX-natverk"
stack natverk "VpcCidr=$VPC_CIDR" "FlowLogDays=14"

echo "==> 4/8 Data: $PREFIX-data (forsta gangen 15-25 min, RDS Multi-AZ)"
if ! stack data "BackupBucketName=$BACKUP_BUCKET" "DbInstanceClass=$DB_KLASS" "DbStorageGb=$DB_LAGRING_GB" \
     "DbMultiAz=$DB_MULTI_AZ" "RdsBackupDays=$RDS_BACKUP_DAGAR" "S3BackupDays=$S3_BACKUP_DAGAR" \
     "DeletionProtection=$SKYDDA_DB"; then
  echo "    Datastacken misslyckades. Orsak:"
  aws cloudformation describe-stack-events --stack-name "$PREFIX-data" \
    --query "StackEvents[?contains(ResourceStatus,'FAILED')].[LogicalResourceId,ResourceStatusReason]" --output text | head -5 | sed 's/^/      /'
  echo "    Galler felet 'free tier customers' (konto pa AWS Free plan) - lagg avvikelsen"
  echo "    i en lokal fil och kor igen (S3-dumparna ger fortfarande 30 dagars DB-backup):"
  echo "      echo RDS_BACKUP_DAGAR=1 >> ../parametrar/lokal.env"
  echo "    Stoppas sedan aven Multi-AZ: echo DB_MULTI_AZ=false >> ../parametrar/lokal.env"
  exit 1
fi

echo "==> 5/8 IAM: $PREFIX-iam (roller for servrar, IT-drift och konsult)"
stack iam "AdminCidr=$ADMIN_CIDR"

echo "==> 6/8 Webb: $PREFIX-webb (ALB + Auto Scaling, vantar tills alla servrar signalerat, 5-10 min)"
stack webb "AdminCidr=$ADMIN_CIDR" "InstanceType=$INSTANSTYP" "AsgMin=$ASG_MIN" "AsgMax=$ASG_MAX" \
  "CpuTarget=$CPU_MAL" "MonthEndMin=$MANADSSKIFTE_MIN"

echo "==> 7/8 Overvakning: $PREFIX-overvakning (vantar tills agenten kor pa alla servrar)"
stack overvakning "AlarmEmail=$LARM_EPOST" "LogDays=$LOGG_DAGAR" "CpuLimit=$CPU_GRANS" \
  "MemLimit=$MINNE_GRANS" "DiskLimit=$DISK_GRANS"

echo "==> 8/8 Budget: $PREFIX-budget i us-east-1 ($BUDGET_USD USD/man, AWS Budgets ar en global tjanst)"
REGION=us-east-1 stack budget "AlarmEmail=$LARM_EPOST" "BudgetUsd=$BUDGET_USD"

TG=$(ut webb TargetGroupArn)
FRISKA=0
for _ in $(seq 1 30); do
  FRISKA=$(aws elbv2 describe-target-health --target-group-arn "$TG" \
    --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)
  [ "$FRISKA" -ge "$ASG_MIN" ] && break
  sleep 10
done
PREN=$(aws sns list-subscriptions-by-topic --topic-arn "$(ut overvakning AlarmTopicArn)" \
  --query 'Subscriptions[0].SubscriptionArn' --output text)

echo ""
echo "    Klart. Alla fem stackarna ar skapade fran repot."
echo "    Portalen:  $(ut webb WebUrl)   ($FRISKA friska servrar)"
echo "    Admin:     $(ut webb WebUrl)/wp-admin bara fran $ADMIN_CIDR"
echo "    Dashboard: $(ut overvakning DashboardUrl)"
[ "$PREN" = PendingConfirmation ] && echo "    VIKTIGT: bekrafta prenumerationen i mejlet fran AWS Notifications till $LARM_EPOST"
echo ""
echo "    Forsta gangen: installera WordPress via adressen ovan (fran din IP)."
echo "    Servrarna styrs utan SSH: aws ssm start-session --target <instans-id>"
echo ""
echo "    Verifiera:  bash verify.sh       Belastning: bash last.sh"
echo "    Fel:        bash fel.sh          Zonbortfall: bash zon.sh"
echo "    Backup:     bash backup.sh       Kontorsnatet: bash andring.sh"
echo "    Riv ner:    bash teardown.sh"
