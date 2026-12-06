#!/bin/bash
# =============================================================
# innehall.sh - Nordvik Fastigheter AB, hyresgastportal
# Bygger portalens innehall fran repot: sajtens namn, sidorna
# (Start, Bo hos oss, Felanmalan, Nyheter, Kontakt, Om portalen)
# och tre nyheter. Innehallet ligger i ../wordpress/ som vanliga
# filer och skickas till en frisk webbserver via SSM (ingen SSH),
# dar WP-CLI lagger in det. Kan koras om.
#
#   bash innehall.sh
#
# Forutsatter att WordPress ar installerat (forsta besoket pa /wp-admin).
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"
cd "$(dirname "$0")" || exit 1
# shellcheck source=../parametrar/nordvik.env
source "../parametrar/nordvik.env"

ut() { aws cloudformation describe-stacks --stack-name "$PREFIX-$1" \
  --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text; }
TG=$(ut webb TargetGroupArn); URL=$(ut webb WebUrl)
ID=$(aws elbv2 describe-target-health --target-group-arn "$TG" \
  --query "TargetHealthDescriptions[?TargetHealth.State=='healthy'].Target.Id | [0]" --output text)
[ -z "$ID" ] || [ "$ID" = None ] && { echo "Ingen frisk server bakom load balancern"; exit 1; }

echo "Nordvik - portalens innehall fran repot, $(date '+%Y-%m-%d %H:%M'), server $ID"
PAKET=$(tar -C ../wordpress -czf - . | base64 -w0)
KOMMANDO="set -e; D=/tmp/nordvik-innehall; rm -rf \$D; mkdir -p \$D
echo $PAKET | base64 -d | tar -xzf - -C \$D
bash \$D/innehall.sh; rm -rf \$D"
CID=$(aws ssm send-command --instance-ids "$ID" --document-name AWS-RunShellScript \
  --comment "Nordvik: portalens innehall" --timeout-seconds 300 \
  --parameters "$(jq -cn --arg c "$KOMMANDO" '{commands:[$c], executionTimeout:["300"]}')" \
  --query Command.CommandId --output text) || exit 1

STATUS=Pending
for _ in $(seq 1 60); do
  sleep 5
  STATUS=$(aws ssm get-command-invocation --command-id "$CID" --instance-id "$ID" --query Status --output text 2>/dev/null || echo Pending)
  case "$STATUS" in Pending|InProgress|Delayed) ;; *) break ;; esac
done
aws ssm get-command-invocation --command-id "$CID" --instance-id "$ID" \
  --query '[StandardOutputContent,StandardErrorContent]' --output text | tr -d '\r' | sed '/^$/d;/^None$/d;s/^/    /'
echo ""
if [ "$STATUS" = Success ]; then
  echo "    Klart. Oppna portalen: $URL"
else
  echo "    Status: $STATUS"; exit 1
fi
