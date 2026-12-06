#!/bin/bash
# =============================================================
# verify.sh - Nordvik Fastigheter AB, hyresgastportal
# Verifierar varje delmoment mot den miljo som faktiskt kor:
#   1. IaC         stackarna ar klara och inget ar andrat utanfor koden
#   2. IAM         roller och grupper provas i IAM policy simulator
#   3. Natverk     databasen ar onatbar, admin spärrad, inga admin-portar
#   4. Data        Multi-AZ, EFS i tva zoner, backup som servrarna inte kan radera
#   5. Skalbarhet  ALB, fordelning over zoner, min/max och schemalagd skalning
#   6. Overvakning agent, larm med Nordviks granser, canary och budget
#   7. Sverige     allt ligger i eu-north-1
#
#   bash verify.sh
# Last, fel och zonbortfall testas separat: last.sh, fel.sh, zon.sh
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"
cd "$(dirname "$0")" || exit 1
# shellcheck source=../parametrar/nordvik.env
source "../parametrar/nordvik.env"

ut() { aws cloudformation describe-stacks --stack-name "$PREFIX-$1" \
  --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text 2>/dev/null; }
ALB_DNS=$(ut webb AlbDnsName)
[ -n "$ALB_DNS" ] && [ "$ALB_DNS" != "None" ] || { echo "Stacken $PREFIX-webb saknas. Kor deploy.sh forst."; exit 1; }
KONTO=$(aws sts get-caller-identity --query Account --output text)
ASG=$(ut webb AsgName);          TG=$(ut webb TargetGroupArn)
ADMIN_CIDR=$(ut webb AdminCidr); BUCKET=$(ut data BackupBucket)
DB_ID=$(ut data DbInstanceId);   DB_HOST=$(ut data DbEndpoint)
WEB_ROLE=$(ut iam WebRoleArn);   DRIFT_ROLE=$(ut iam DriftRoleArn); KONSULT_ROLE=$(ut iam KonsultRoleArn)
ALB_ARN=$(aws elbv2 describe-load-balancers --names "$PREFIX-alb" --query 'LoadBalancers[0].LoadBalancerArn' --output text)
CANARY=$(ut overvakning CanaryFunction)
IDAG="db/wordpress-$(date -u +%Y%m%d).sql.gz"

# ---------- hjalpfunktioner ----------
OK=0; FEL=0
resultat() {  # beskrivning forvantat faktiskt
  local s="OK"
  if [ "$2" = "$3" ]; then OK=$((OK+1)); else s="FEL"; FEL=$((FEL+1)); fi
  printf "  %-58s forvantat %-13s fick %-13s [%s]\n" "$1" "$2" "$3" "$s"
}
rubrik() { echo ""; echo "==> $1"; }
jn() { "$@" >/dev/null 2>&1 && echo JA || echo NEJ; }
tcp() {  # host port -> TILLATET/BLOCKERAT/STANGD
  local out rc
  out=$(timeout 4 bash -c "</dev/tcp/$1/$2" 2>&1); rc=$?
  if [ $rc -eq 0 ]; then echo TILLATET; elif [ $rc -eq 124 ]; then echo BLOCKERAT
  elif [[ $out == *refused* ]]; then echo STANGD; else echo BLOCKERAT; fi
}
http() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://$ALB_DNS$1"; }
drift() {  # stack -> IN_SYNC eller DRIFTED
  local id s=""
  id=$(aws cloudformation detect-stack-drift --stack-name "$1" --query StackDriftDetectionId --output text)
  for _ in $(seq 1 60); do
    s=$(aws cloudformation describe-stack-drift-detection-status --stack-drift-detection-id "$id" --query DetectionStatus --output text)
    [ "$s" != DETECTION_IN_PROGRESS ] && break; sleep 3
  done
  aws cloudformation describe-stack-drift-detection-status --stack-drift-detection-id "$id" --query StackDriftStatus --output text
}
sim() {  # principal-arn atgard resurs [kontext...] -> allowed / explicitDeny / implicitDeny
  local arn="$1" atg="$2" res="$3"; shift 3
  local ctx=()
  for k in "$@"; do ctx+=("$k"); done
  if [ ${#ctx[@]} -gt 0 ]; then
    aws iam simulate-principal-policy --policy-source-arn "$arn" --action-names "$atg" --resource-arns "$res" \
      --context-entries "${ctx[@]}" --query 'EvaluationResults[0].EvalDecision' --output text
  else
    aws iam simulate-principal-policy --policy-source-arn "$arn" --action-names "$atg" --resource-arns "$res" \
      --query 'EvaluationResults[0].EvalDecision' --output text
  fi
}
MFA="ContextKeyName=aws:MultiFactorAuthPresent,ContextKeyValues=true,ContextKeyType=boolean"
UTAN_MFA="ContextKeyName=aws:MultiFactorAuthPresent,ContextKeyValues=false,ContextKeyType=boolean"
ip() { echo "ContextKeyName=aws:SourceIp,ContextKeyValues=$1,ContextKeyType=ip"; }
region() { echo "ContextKeyName=aws:RequestedRegion,ContextKeyValues=$1,ContextKeyType=string"; }
pa_server() {  # instans-id kommando -> utskrift (SSM Run Command, ingen SSH)
  local id
  id=$(aws ssm send-command --instance-ids "$1" --document-name AWS-RunShellScript \
    --parameters "$(jq -cn --arg c "$2" '{commands:[$c]}')" --query Command.CommandId --output text) || return 1
  aws ssm wait command-executed --command-id "$id" --instance-id "$1" 2>/dev/null
  aws ssm get-command-invocation --command-id "$id" --instance-id "$1" \
    --query StandardOutputContent --output text | tr -d '\r' | sed '/^$/d'
}

echo "Nordvik hyresgastportal - verifiering, $(date '+%Y-%m-%d %H:%M')"
echo "Portal: http://$ALB_DNS   Admin-nat: $ADMIN_CIDR"
read -r -a SERVRAR <<<"$(aws elbv2 describe-target-health --target-group-arn "$TG" \
  --query "TargetHealthDescriptions[?TargetHealth.State=='healthy'].Target.Id" --output text)"

# ---------- 1. IaC ----------
rubrik "1/7 IaC: stackarna och drift (Delmoment 5)"
for lager in natverk data iam webb overvakning; do
  S=$(aws cloudformation describe-stacks --stack-name "$PREFIX-$lager" --query 'Stacks[0].StackStatus' --output text)
  D=$(drift "$PREFIX-$lager")
  resultat "$PREFIX-$lager: klar och utan drift" "JA/IN_SYNC" "$([[ "$S" =~ _COMPLETE$ ]] && echo JA || echo "$S")/$D"
done

# ---------- 2. IAM ----------
rubrik "2/7 IAM: least privilege, provat i IAM policy simulator (Delmoment 2)"
OBJ="arn:aws:s3:::$BUCKET/db/test.sql.gz"
SECRET=$(ut data DbSecretArn)
ANNAN_IP="203.0.113.10"
echo "    Serverrollen $PREFIX-web-role"
resultat "  skriva backup i S3"                        allowed      "$(sim "$WEB_ROLE" s3:PutObject "$OBJ")"
resultat "  lasa backup i S3"                          allowed      "$(sim "$WEB_ROLE" s3:GetObject "$OBJ")"
resultat "  radera backup i S3"                        explicitDeny "$(sim "$WEB_ROLE" s3:DeleteObject "$OBJ")"
resultat "  lasa databasens hemlighet"                 allowed      "$(sim "$WEB_ROLE" secretsmanager:GetSecretValue "$SECRET")"
resultat "  stanga av en server"                       implicitDeny "$(sim "$WEB_ROLE" ec2:TerminateInstances "*")"
SE=$(region eu-north-1)   # rollerna nekas allt utanfor Stockholm, sa simulatorn far veta regionen
echo "    Konsultrollen $PREFIX-konsult-read"
resultat "  lasa instanser"                            allowed      "$(sim "$KONSULT_ROLE" ec2:DescribeInstances "*" "$SE")"
resultat "  lasa larm"                                 allowed      "$(sim "$KONSULT_ROLE" cloudwatch:DescribeAlarms "*" "$SE")"
resultat "  lasa loggar"                               allowed      "$(sim "$KONSULT_ROLE" logs:FilterLogEvents "*" "$SE")"
resultat "  stanga av en server"                       implicitDeny "$(sim "$KONSULT_ROLE" ec2:TerminateInstances "*" "$SE")"
resultat "  lasa backup (persondata)"                  explicitDeny "$(sim "$KONSULT_ROLE" s3:GetObject "$OBJ" "$SE")"
resultat "  lasa databasens hemlighet"                 explicitDeny "$(sim "$KONSULT_ROLE" secretsmanager:GetSecretValue "$SECRET" "$SE")"
resultat "  logga in pa en server (SSM)"               explicitDeny "$(sim "$KONSULT_ROLE" ssm:StartSession "*" "$SE")"
echo "    Driftrollen $PREFIX-drift-admin"
resultat "  starta server i Sverige"                   allowed      "$(sim "$DRIFT_ROLE" ec2:RunInstances "*" "$(region eu-north-1)")"
resultat "  starta server i Irland (data utanfor Sverige)" explicitDeny "$(sim "$DRIFT_ROLE" ec2:RunInstances "*" "$(region eu-west-1)")"
echo "    Anvandarna: far bara ta sin roll, med MFA (och admin-natet for drift)"
U_DRIFT="arn:aws:iam::$KONTO:user/$PREFIX-drift-1"; U_KONS="arn:aws:iam::$KONTO:user/$PREFIX-konsult"
resultat "  drift-1 tar driftrollen, MFA + admin-natet" allowed      "$(sim "$U_DRIFT" sts:AssumeRole "$DRIFT_ROLE" "$MFA" "$(ip "${ADMIN_CIDR%/*}")")"
resultat "  drift-1 tar driftrollen fran annat nat"     implicitDeny "$(sim "$U_DRIFT" sts:AssumeRole "$DRIFT_ROLE" "$MFA" "$(ip "$ANNAN_IP")")"
resultat "  drift-1 tar driftrollen utan MFA"           implicitDeny "$(sim "$U_DRIFT" sts:AssumeRole "$DRIFT_ROLE" "$UTAN_MFA" "$(ip "${ADMIN_CIDR%/*}")")"
resultat "  drift-1 startar en server utan roll"        implicitDeny "$(sim "$U_DRIFT" ec2:RunInstances "*")"
resultat "  konsulten tar konsultrollen med MFA"        allowed      "$(sim "$U_KONS" sts:AssumeRole "$KONSULT_ROLE" "$MFA")"
resultat "  konsulten tar driftrollen"                  implicitDeny "$(sim "$U_KONS" sts:AssumeRole "$DRIFT_ROLE" "$MFA" "$(ip "${ADMIN_CIDR%/*}")")"
NYCKLAR=0
for u in drift-1 drift-2 drift-3 konsult; do
  NYCKLAR=$((NYCKLAR + $(aws iam list-access-keys --user-name "$PREFIX-$u" --query 'length(AccessKeyMetadata)' --output text)))
done
resultat "Lagrade atkomstnycklar (anvandare)"            0 "$NYCKLAR"

# ---------- 3. Natverk och sakerhet ----------
rubrik "3/7 Natverk och sakerhet: defense in depth (Delmoment 3)"
DB_IP=$(getent hosts "$DB_HOST" | awk '{print $1}')
resultat "Databasen: ingen publik adress (PubliclyAccessible)" False "$(aws rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].PubliclyAccessible' --output text)"
resultat "Databasens adress ar privat ($DB_IP)"          JA "$([[ "$DB_IP" =~ ^10\. ]] && echo JA || echo NEJ)"
resultat "Databasen fran internet (port 3306)"           BLOCKERAT "$(tcp "$DB_HOST" 3306)"
RT=$(ut natverk DataRouteTableId)
resultat "Datasubnaten: routes ut till internet"         0 "$(aws ec2 describe-route-tables --route-table-ids "$RT" \
  --query "length(RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'])" --output text)"
resultat "db-sg: regler fran IP-adresser (bara fran web-sg)" 0 "$(aws ec2 describe-security-groups --group-ids "$(ut natverk DbSecurityGroupId)" \
  --query 'length(SecurityGroups[0].IpPermissions[].IpRanges[])' --output text)"
resultat "Portalen fran internet (/)"                    200 "$(curl -sL -o /dev/null -w '%{http_code}' --max-time 10 "http://$ALB_DNS/")"
resultat "/wp-admin fran annat nat an admin-natet"       403 "$(http /wp-admin/)"
resultat "/wp-admin/admin-ajax.php (behovs av sajten)"   400 "$(http /wp-admin/admin-ajax.php)"
ETT="${SERVRAR[0]}"
PUBLIK=$(aws ec2 describe-instances --instance-ids "$ETT" --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
resultat "HTTP direkt till en webbserver (forbi ALB)"    BLOCKERAT "$(tcp "$PUBLIK" 80)"
resultat "SSH till en webbserver"                        BLOCKERAT "$(tcp "$PUBLIK" 22)"
INST() { aws ec2 describe-instances --instance-ids "${SERVRAR[@]}" --query "Reservations[].Instances[].$1" --output text | tr '\t' '\n' | sort -u | xargs; }
resultat "Servrarna: key pair (SSH-nyckel)"              None "$(k=$(INST KeyName); echo "${k:-None}")"
resultat "Servrarna: IMDSv2 kravs"                       required "$(INST MetadataOptions.HttpTokens)"
resultat "Servrarna: krypterad disk"                     True "$(aws ec2 describe-volumes --filters "Name=attachment.instance-id,Values=$ETT" \
  --query 'Volumes[0].Encrypted' --output text)"
resultat "VPC Flow Logs aktiva"                          ACTIVE "$(aws ec2 describe-flow-logs --filter "Name=resource-id,Values=$(ut natverk VpcId)" \
  --query 'FlowLogs[0].FlowLogStatus' --output text)"

# ---------- 4. Data och backup ----------
rubrik "4/7 Storage, databas och backup (Delmoment 4)"
rdb() { aws rds describe-db-instances --db-instance-identifier "$DB_ID" --query "DBInstances[0].$1" --output text; }
resultat "RDS Multi-AZ (standby i andra zonen)"          "$( [ "$DB_MULTI_AZ" = true ] && echo True || echo False)" "$(rdb MultiAZ)"
echo "    Primar i $(rdb AvailabilityZone), standby i $(rdb SecondaryAvailabilityZone)"
resultat "RDS automatiska backuper (dagar)"              "$RDS_BACKUP_DAGAR" "$(rdb BackupRetentionPeriod)"
resultat "RDS krypterad"                                 True "$(rdb StorageEncrypted)"
EFS=$(ut data FileSystemId)
resultat "EFS: mount targets i tva zoner"                2 "$(aws efs describe-mount-targets --file-system-id "$EFS" \
  --query 'length(MountTargets[].AvailabilityZoneName)' --output text)"
resultat "EFS krypterad"                                 True "$(aws efs describe-file-systems --file-system-id "$EFS" --query 'FileSystems[0].Encrypted' --output text)"
for id in "${SERVRAR[@]}"; do
  RAD=$(pa_server "$id" "mountpoint -q /var/www/html/wp-content && echo EFS || echo INGEN-EFS; \
    /usr/local/bin/nordvik-mysql mysql -N -e 'SELECT 1' wordpress >/dev/null 2>&1 && echo DB-OK || echo DB-NEJ" | xargs)
  resultat "$id: EFS monterad, databas nas"            "EFS DB-OK" "$RAD"
done
resultat "Backup-bucket: versionering"                   Enabled "$(aws s3api get-bucket-versioning --bucket "$BUCKET" --query Status --output text)"
resultat "Backup-bucket: livscykel 30 dagar (db/ filer/)" "$S3_BACKUP_DAGAR/$S3_BACKUP_DAGAR" "$(aws s3api get-bucket-lifecycle-configuration --bucket "$BUCKET" \
  --query "[Rules[?ID=='databasdumpar-30-dagar'].Expiration.Days | [0], Rules[?ID=='filer-gamla-versioner-30-dagar'].NoncurrentVersionExpiration.NoncurrentDays | [0]]" --output text | tr '\t' '/')"
echo "    Kor backup pa $ETT (databas och filer)..."
pa_server "$ETT" "/usr/local/bin/nordvik-backup --tvinga 2>&1 | tail -2" | sed 's/^/      /'
resultat "Dagens databasdump i S3 (${IDAG#db/})"         JA "$(jn aws s3api head-object --bucket "$BUCKET" --key "$IDAG")"
RADERA=$(pa_server "$ETT" "source /etc/nordvik.conf; aws s3 rm s3://\$BACKUP_BUCKET/$IDAG 2>&1 | grep -q AccessDenied && echo NEKAD || echo RADERAD")
resultat "Servern forsoker radera dagens backup"         NEKAD "$RADERA"
resultat "Backupen finns kvar efter forsoket"            JA "$(jn aws s3api head-object --bucket "$BUCKET" --key "$IDAG")"

# ---------- 5. Skalbarhet ----------
rubrik "5/7 Skalbarhet och tillganglighet (Delmoment 6)"
resultat "ALB aktiv i tva zoner"                         "active/2" "$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" \
  --query 'LoadBalancers[0].[State.Code,length(AvailabilityZones)]' --output text | tr '\t' '/')"
asg() { aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" --query "AutoScalingGroups[0].$1" --output text; }
DESIRED=$(asg DesiredCapacity)
resultat "Friska servrar bakom ALB (= desired $DESIRED)" "$DESIRED" "${#SERVRAR[@]}"
echo "    20 anrop till /server.txt:"
SVAR=$(for _ in $(seq 1 20); do curl -s --max-time 5 "http://$ALB_DNS/server.txt"; done)
sort <<<"$SVAR" | uniq -c | sed 's/^/      /'
resultat "Olika zoner som svarade"                       2 "$(awk '{print $2}' <<<"$SVAR" | sort -u | grep -c 'eu-north')"
resultat "Min / max servrar"                             "$ASG_MIN/$ASG_MAX" "$(asg MinSize)/$(asg MaxSize)"
resultat "Health check-typ"                              ELB "$(asg HealthCheckType)"
resultat "Target tracking, mal for snitt-CPU (%)"        "$CPU_MAL" "$(aws autoscaling describe-policies --auto-scaling-group-name "$ASG" \
  --query 'ScalingPolicies[0].TargetTrackingConfiguration.TargetValue' --output text | cut -d. -f1)"
echo "    Schemalagd skalning (manadsskiftet):"
aws autoscaling describe-scheduled-actions --auto-scaling-group-name "$ASG" \
  --query 'ScheduledUpdateGroupActions[].[Recurrence,TimeZone,MinSize]' --output text \
  | awk '{printf "      cron %s %s %s %s %s (%s): min %s servrar\n", $1, $2, $3, $4, $5, $6, $7}'
resultat "Schemalagda atgarder (25:e och 3:e)"           2 "$(aws autoscaling describe-scheduled-actions --auto-scaling-group-name "$ASG" \
  --query 'length(ScheduledUpdateGroupActions)' --output text)"

# ---------- 6. Overvakning ----------
rubrik "6/7 Central monitorering (Delmoment 7)"
for id in "${SERVRAR[@]}"; do
  resultat "$id: CloudWatch-agenten kor"               running "$(pa_server "$id" \
    "/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a status | jq -r .status")"
done
for m in mem_used_percent disk_used_percent; do
  resultat "Matvarde $m for gruppen finns"             JA "$([ "$(aws cloudwatch list-metrics --namespace CWAgent --metric-name "$m" \
    --dimensions "Name=AutoScalingGroupName,Value=$ASG" --query 'length(Metrics)' --output text)" -gt 0 ] && echo JA || echo NEJ)"
done
larm() { aws cloudwatch describe-alarms --alarm-names "$PREFIX-$1" \
  --query "MetricAlarms[0].[Threshold,Period,EvaluationPeriods]" --output text | awk '{printf "%d%%/%dx%ds", $1, $3, $2}'; }
resultat "Larm CPU (grans/antal x period)"               "${CPU_GRANS}%/5x60s" "$(larm cpu-hog)"
resultat "Larm minne"                                    "${MINNE_GRANS}%/5x60s" "$(larm minne-hogt)"
resultat "Larm disk"                                     "${DISK_GRANS}%/1x300s" "$(larm disk-full)"
resultat "Larm som skickar till driftmejlet (SNS)"       9 "$(aws cloudwatch describe-alarms --alarm-name-prefix "$PREFIX-" \
  --query "length(MetricAlarms[?contains(AlarmActions[0], '$PREFIX-larm')])" --output text)"
resultat "E-postprenumerationen bekraftad"               JA "$(aws sns list-subscriptions-by-topic --topic-arn "$(ut overvakning AlarmTopicArn)" \
  --query 'Subscriptions[0].SubscriptionArn' --output text | grep -q '^arn:' && echo JA || echo NEJ)"
SVARF=$(mktemp); trap 'rm -f "$SVARF"' EXIT
aws lambda invoke --function-name "$CANARY" "$SVARF" >/dev/null
resultat "Canaryn ser portalen utifran $(jq -c . "$SVARF")" 1 "$(jq -r .uppe "$SVARF")"
resultat "Budget per manad (USD)"                        "$BUDGET_USD" "$(aws budgets describe-budget --account-id "$KONTO" \
  --budget-name "$PREFIX-manadsbudget" --query 'Budget.BudgetLimit.Amount' --output text 2>/dev/null | cut -d. -f1)"

# ---------- 7. Sverige ----------
rubrik "7/7 All data i Sverige"
resultat "Backup-bucketens region"                       eu-north-1 "$(aws s3api get-bucket-location --bucket "$BUCKET" --query LocationConstraint --output text)"
resultat "Databasens zoner"                              eu-north-1 "$(aws rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].AvailabilityZone' --output text | sed 's/[a-z]$//')"
resultat "Webbservrarnas zoner"                          eu-north-1 "$(INST Placement.AvailabilityZone | tr ' ' '\n' | sed 's/[a-z]$//' | sort -u | xargs)"

echo ""
echo "==> Sammanfattning: ${OK} OK, ${FEL} FEL"
echo "    Nasta steg: bash last.sh, bash fel.sh, bash zon.sh, bash backup.sh"
