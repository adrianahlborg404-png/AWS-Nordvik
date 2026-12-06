#!/bin/bash
# =============================================================
# last.sh - Nordvik Fastigheter AB, hyresgastportal
# Visar att portalen klarar manadsskiftets topp (upp mot 120 samtidiga
# besokare) genom att skala ut av sig sjalv:
#   1. Startar BESOKARE simulerade besokare fran CloudShell. Varje
#      besokare laddar en sida, laser i 2-6 sekunder och laddar nasta.
#   2. Foljer snitt-CPU, antal servrar och friska servrar i ALB var 30:e s
#   3. Sammanfattar: antal sidvisningar, andel lyckade, svarstid och
#      Auto Scalings egen logg over vad den gjorde och varfor
#
#   bash last.sh               # 120 besokare i 12 minuter
#   bash last.sh 120 15
#   bash last.sh cpu 8         # syntetisk CPU-last pa servrarna i stallet
#
# Efter testet skalar gruppen in igen efter cirka 15 minuter under malet.
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"
cd "$(dirname "$0")" || exit 1
# shellcheck source=../parametrar/nordvik.env
source "../parametrar/nordvik.env"

LAGE=besokare
if [ "${1:-}" = cpu ]; then LAGE=cpu; shift; MINUTER="${1:-8}"; else BESOKARE="${1:-120}"; MINUTER="${2:-12}"; fi
ut() { aws cloudformation describe-stacks --stack-name "$PREFIX-webb" \
  --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue" --output text; }
ASG=$(ut AsgName); TG=$(ut TargetGroupArn); ALB_DNS=$(ut AlbDnsName)
asg() { aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "AutoScalingGroups[0].$1" --output text; }
cpu() {
  aws cloudwatch get-metric-statistics --namespace AWS/EC2 --metric-name CPUUtilization \
    --dimensions "Name=AutoScalingGroupName,Value=$ASG" --statistics Average --period 60 \
    --start-time "$(date -u -d '-3 min' +%Y-%m-%dT%H:%M:%SZ)" --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --query 'sort_by(Datapoints,&Timestamp)[-1].Average' --output text | awk '{ if ($1=="None") print "-"; else printf "%.0f%%", $1 }'
}
friska() { aws elbv2 describe-target-health --target-group-arn "$TG" \
  --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text; }

FORE=$(asg DesiredCapacity)
echo "Nordvik - belastningstest, $(date '+%Y-%m-%d %H:%M')"
echo "Grupp $ASG: $FORE servrar, mal snitt-CPU $CPU_MAL %, max $ASG_MAX servrar"
echo ""
LOGG=$(mktemp -d)
STOPP=$(( $(date +%s) + MINUTER * 60 ))
PIDS=()
trap 'kill "${PIDS[@]}" 2>/dev/null; rm -rf "$LOGG"' EXIT

if [ "$LAGE" = besokare ]; then
  echo "==> Startar $BESOKARE besokare i $MINUTER minuter mot http://$ALB_DNS"
  SIDOR=("/" "/?p=1" "/?s=hyra" "/?s=felanmalan" "/?page_id=2")
  for b in $(seq 1 "$BESOKARE"); do
    (
      while [ "$(date +%s)" -lt "$STOPP" ]; do
        S="${SIDOR[$((RANDOM % ${#SIDOR[@]}))]}"
        curl -s -o /dev/null --max-time 15 -w '%{http_code} %{time_total}\n' "http://$ALB_DNS$S" >> "$LOGG/b$b" 2>/dev/null
        sleep $((RANDOM % 5 + 2))
      done
    ) &
    PIDS+=($!)
    sleep 0.05
  done
else
  echo "==> Syntetisk CPU-last i $MINUTER minuter pa servrarna (SSM Run Command)"
  read -r -a IDS <<<"$(asg "Instances[?LifecycleState=='InService'].InstanceId")"
  aws ssm send-command --instance-ids "${IDS[@]}" --document-name AWS-RunShellScript \
    --parameters "$(jq -cn --arg c "timeout $((MINUTER * 60))s bash -c 'for c in \$(seq \$(nproc)); do yes > /dev/null & done; wait' || true" '{commands:[$c]}')" \
    --query Command.CommandId --output text | sed 's/^/    kommando-id /'
fi

echo ""
echo "==> Foljer gruppen var 30:e sekund"
printf "    %-8s %-9s %-9s %-10s %-13s %s\n" TID SNITT-CPU ONSKADE "I TJANST" "FRISKA I ALB" "SIDVISNINGAR"
MAXD="$FORE"
while [ "$(date +%s)" -lt "$STOPP" ]; do
  D=$(asg DesiredCapacity); I=$(asg "length(Instances[?LifecycleState=='InService'])")
  [ "$D" -gt "$MAXD" ] && MAXD="$D"
  N=$(cat "$LOGG"/b* 2>/dev/null | wc -l)
  printf "    %-8s %-9s %-9s %-10s %-13s %s\n" "$(date +%H:%M:%S)" "$(cpu)" "$D" "$I" "$(friska)" "$N"
  sleep 30
done
kill "${PIDS[@]}" 2>/dev/null
wait 2>/dev/null

echo ""
echo "==> Sammanfattning"
echo "    Servrar fore: $FORE, som mest under testet: $MAXD, nu friska bakom ALB: $(friska)"
if [ "$LAGE" = besokare ]; then
  cat "$LOGG"/b* > "$LOGG/alla" 2>/dev/null
  TOT=$(wc -l < "$LOGG/alla"); OKN=$(grep -c '^200 ' "$LOGG/alla")
  echo "    Sidvisningar: $TOT, lyckade (200): $OKN ($(awk -v a="$OKN" -v b="$TOT" 'BEGIN{ if (b>0) printf "%.1f", 100*a/b; else print 0 }') %)"
  awk '{print $2}' "$LOGG/alla" | sort -n | awk '{a[NR]=$1} END { if (NR>0) printf "    Svarstid: median %.2f s, 95:e percentil %.2f s\n", a[int(NR*0.5)+1], a[int(NR*0.95)] }'
  grep -v '^200 ' "$LOGG/alla" | awk '{print $1}' | sort | uniq -c | sed 's/^/    Svar med kod: /'
fi
echo ""
echo "==> Auto Scalings logg (senaste aktiviteterna)"
aws autoscaling describe-scaling-activities --auto-scaling-group-name "$ASG" \
  --query 'Activities[:4].[StartTime,StatusCode,Description,Cause]' --output text \
  | sed -e 's/^/    /' -e 's/\t/\n      /g'
echo ""
echo "    Gruppen skalar in till $ASG_MIN igen efter cirka 15 minuter under malet."
