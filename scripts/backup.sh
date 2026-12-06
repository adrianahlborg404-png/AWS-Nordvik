#!/bin/bash
# =============================================================
# backup.sh - Nordvik Fastigheter AB, hyresgastportal
# Visar backupkedjan fran borjan till slut:
#   1. Kor backupen pa en server nu (databasdump + uppladdade filer)
#   2. Visar vad som finns i S3 och vilka livscykelregler som galler
#   3. Aterlasning: dagens dump lases in i en tillfallig databas och jamfors
#   4. Servern forsoker radera backupen, och nekas
#   5. RDS egna backuper: senaste tidpunkt att aterstalla till
#
#   bash backup.sh
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"
cd "$(dirname "$0")" || exit 1
# shellcheck source=../parametrar/nordvik.env
source "../parametrar/nordvik.env"

ut() { aws cloudformation describe-stacks --stack-name "$PREFIX-$1" \
  --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text; }
TG=$(ut webb TargetGroupArn); BUCKET=$(ut data BackupBucket); DB_ID=$(ut data DbInstanceId)
ID=$(aws elbv2 describe-target-health --target-group-arn "$TG" \
  --query "TargetHealthDescriptions[?TargetHealth.State=='healthy'].Target.Id | [0]" --output text)
DUMP="db/wordpress-$(date -u +%Y%m%d).sql.gz"
pa_server() {
  local c
  c=$(aws ssm send-command --instance-ids "$ID" --document-name AWS-RunShellScript \
    --parameters "$(jq -cn --arg c "$1" '{commands:[$c]}')" --query Command.CommandId --output text) || return 1
  aws ssm wait command-executed --command-id "$c" --instance-id "$ID" 2>/dev/null
  aws ssm get-command-invocation --command-id "$c" --instance-id "$ID" \
    --query '[StandardOutputContent,StandardErrorContent]' --output text | tr -d '\r' | sed '/^$/d;/^None$/d'
}

echo "Nordvik - backup och aterlasning, $(date '+%Y-%m-%d %H:%M'), server $ID"
echo ""
echo "==> 1/5 Backup nu (samma skript som timern kor kl 02 varje natt)"
pa_server "/usr/local/bin/nordvik-backup --tvinga" | sed 's/^/    /'

echo ""
echo "==> 2/5 Innehall i s3://$BUCKET"
aws s3 ls "s3://$BUCKET/db/" | sed 's/^/    /'
echo "    filer/: $(aws s3 ls "s3://$BUCKET/filer/" --recursive --summarize | awk '/Total Objects/{o=$3} /Total Size/{s=$3} END{printf "%d filer, %.1f MB", o, s/1048576}')"
echo "    Versioner av alla objekt (inklusive tidigare): $(aws s3api list-object-versions --bucket "$BUCKET" \
  --query 'length(Versions)' --output text)"
echo "    Livscykelregler:"
aws s3api get-bucket-lifecycle-configuration --bucket "$BUCKET" \
  --query 'Rules[].[ID,Filter.Prefix || Prefix,Expiration.Days,NoncurrentVersionExpiration.NoncurrentDays]' --output text \
  | awk '{printf "      %-32s %-7s nuvarande raderas efter: %-5s gamla versioner efter: %s dagar\n", $1, $2, $3, $4}'

echo ""
echo "==> 3/5 Aterlasning: dagens dump lases in i en tillfallig databas och jamfors med portalens"
# Riktig aterlasning, inte bara en kontroll av filen. Testdatabasen tas bort efterat.
pa_server "set -e; source /etc/nordvik.conf; M=/usr/local/bin/nordvik-mysql; T=aterlasningstest
aws s3 cp s3://\$BACKUP_BUCKET/$DUMP /tmp/test.sql.gz --only-show-errors
gunzip -t /tmp/test.sql.gz && echo \"Dumpen hamtad fran S3 och hel (gzip OK)\"
\$M mysql -e \"DROP DATABASE IF EXISTS \$T; CREATE DATABASE \$T\"
zcat /tmp/test.sql.gz | \$M mysql \$T
rakna() { \$M mysql -N -e \"\$1\"; }
printf '%-34s %-10s %s\\n' '' portalen aterlast
printf '%-34s %-10s %s\\n' 'Tabeller' \"\$(rakna \"SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='wordpress'\")\" \"\$(rakna \"SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='\$T'\")\"
printf '%-34s %-10s %s\\n' 'Inlagg och sidor (wp_posts)' \"\$(rakna 'SELECT COUNT(*) FROM wordpress.wp_posts')\" \"\$(rakna \"SELECT COUNT(*) FROM \$T.wp_posts\")\"
printf '%-34s %-10s %s\\n' 'Anvandare (wp_users)' \"\$(rakna 'SELECT COUNT(*) FROM wordpress.wp_users')\" \"\$(rakna \"SELECT COUNT(*) FROM \$T.wp_users\")\"
\$M mysql -e \"DROP DATABASE \$T\"; rm -f /tmp/test.sql.gz
echo \"Testdatabasen \$T borttagen igen\"
echo \"Filer: \$(find /var/www/html/wp-content/uploads -type f | wc -l) pa EFS, \$(aws s3 ls s3://\$BACKUP_BUCKET/filer/uploads/ --recursive | wc -l) i S3-backupen\"" | sed 's/^/    /'

echo ""
echo "==> 4/5 Servern forsoker radera backupen"
pa_server "source /etc/nordvik.conf; aws s3 rm s3://\$BACKUP_BUCKET/$DUMP 2>&1 | grep -o 'AccessDenied.*' | head -1" \
  | sed -E 's/[0-9]{12}/<kontonummer>/g; s/^/    /'
echo "    Finns kvar: $(aws s3api head-object --bucket "$BUCKET" --key "$DUMP" >/dev/null 2>&1 && echo JA || echo NEJ)"

echo ""
echo "==> 5/5 RDS automatiska backuper"
aws rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --query 'DBInstances[0].[BackupRetentionPeriod,LatestRestorableTime]' --output text \
  | awk '{printf "    Sparas %s dagar, kan aterstallas till vilken sekund som helst fram till %s\n", $1, $2}'
