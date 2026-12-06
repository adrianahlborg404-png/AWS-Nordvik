#!/bin/bash
# =============================================================
# fel.sh - Nordvik Fastigheter AB, hyresgastportal
# Visar att sajten forblir tillganglig nar en server faller bort:
#   1. Anropar sajten via load balancern varannan sekund i bakgrunden
#   2. Terminerar en webbserver hart (som en krasch, inte en planerad
#      avveckling) - ingen talar om det for load balancern i forvag
#   3. Foljer hur load balancern slutar skicka trafik dit och hur
#      Auto Scaling startar en ersattare som blir frisk
#   4. Sammanfattar: hur manga anrop som lyckades, vilka servrar som
#      svarade fore och efter, och Auto Scalings logg
#
#   bash fel.sh
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"
cd "$(dirname "$0")" || exit 1
# shellcheck source=../parametrar/nordvik.env
source "../parametrar/nordvik.env"

ut() { aws cloudformation describe-stacks --stack-name "$PREFIX-webb" \
  --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text; }
ASG=$(ut AsgName); TG=$(ut TargetGroupArn); ALB_DNS=$(ut AlbDnsName)
asg() { aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "AutoScalingGroups[0].$1" --output text; }
friska() { aws elbv2 describe-target-health --target-group-arn "$TG" \
  --query "TargetHealthDescriptions[?TargetHealth.State=='healthy'].Target.Id" --output text; }

DESIRED=$(asg DesiredCapacity)
read -r -a FORE <<<"$(friska)"
OFFER="${FORE[0]}"
AZ=$(aws ec2 describe-instances --instance-ids "$OFFER" --query 'Reservations[0].Instances[0].Placement.AvailabilityZone' --output text)
echo "Nordvik - feltest (en server kraschar), $(date '+%Y-%m-%d %H:%M')"
echo "Friska servrar fore: ${FORE[*]} (desired $DESIRED)"
echo "Server som kraschar: $OFFER i $AZ"

# 1. Anrop i bakgrunden, en rad per anrop: tid, HTTP-kod, server som svarade
LOGG=$(mktemp); KROPP=$(mktemp)
(
  while :; do
    KOD=$(curl -s --max-time 3 -o "$KROPP" -w '%{http_code}' "http://$ALB_DNS/server.txt" 2>/dev/null) || true
    SERVER=$(head -c 200 "$KROPP" | grep -o '^i-[0-9a-f]* [a-z0-9-]*' || echo "-")
    echo "$(date +%H:%M:%S) $SERVER ${KOD:-000}" >> "$LOGG"
    sleep 2
  done
) &
ANROPARE=$!
trap 'kill $ANROPARE 2>/dev/null; rm -f "$LOGG" "$KROPP"' EXIT
sleep 10

# 2. Kraschen
echo ""
echo "==> $(date +%H:%M:%S) Terminerar $OFFER (simulerad krasch)"
aws ec2 terminate-instances --instance-ids "$OFFER" >/dev/null
T0=$(date +%s)

# 3. Folj forloppet
echo "==> Foljer load balancern och Auto Scaling (max 12 min)"
UTE=""; NY=""; KLAR=""
for _ in $(seq 1 72); do
  sleep 10
  NU=$(( $(date +%s) - T0 ))
  F=$(friska)
  if [ -z "$UTE" ] && ! grep -q "$OFFER" <<<"$F"; then
    UTE=$NU; echo "    +${NU}s  load balancern skickar inte langre trafik till $OFFER"
  fi
  if [ -z "$NY" ]; then
    NY=$(asg "Instances[?InstanceId!='$OFFER' && LifecycleState!='Terminated'].InstanceId" | tr '\t' '\n' \
      | grep -v -x -F -f <(printf '%s\n' "${FORE[@]}") | head -1)
    [ -n "$NY" ] && echo "    +${NU}s  Auto Scaling har startat ersattaren $NY"
  fi
  if [ -n "$NY" ] && grep -q "$NY" <<<"$F"; then
    KLAR=$NU; echo "    +${NU}s  ersattaren $NY ar frisk och far trafik"; break
  fi
done
sleep 10
kill $ANROPARE 2>/dev/null

# 4. Sammanfattning
TOTALT=$(wc -l < "$LOGG"); LYCKADE=$(grep -c ' 200$' "$LOGG")
echo ""
echo "==> Sammanfattning"
echo "    Anrop via load balancern under testet: $TOTALT, lyckade (200): $LYCKADE, misslyckade: $((TOTALT - LYCKADE))"
if [ "$LYCKADE" -lt "$TOTALT" ]; then
  echo "    Misslyckade anrop (tid och kod):"
  grep -v ' 200$' "$LOGG" | awk '{print "      " $1, $NF}'
fi
echo "    Tid tills load balancern slutade anvanda den kraschade servern: ${UTE:--}s"
echo "    Tid tills ersattaren var frisk och fick trafik: ${KLAR:--}s"
echo "    Servrar som svarade (antal anrop):"
awk '$2 ~ /^i-/ {print $2, $3}' "$LOGG" | sort | uniq -c | sed 's/^/      /'
echo ""
echo "==> Auto Scalings logg"
aws autoscaling describe-scaling-activities --auto-scaling-group-name "$ASG" \
  --query 'Activities[:2].[StartTime,StatusCode,Description,Cause]' --output text \
  | sed -e 's/^/    /' -e 's/\t/\n      /g'
