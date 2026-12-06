#!/bin/bash
# =============================================================
# zon.sh - Nordvik Fastigheter AB, hyresgastportal
# Simulerar att en hel Availability Zone faller bort, medan portalen
# anropas varannan sekund:
#   1. Zonen som faller bort ar den dar databasens primar ligger (det
#      varsta fallet: bade webb och databas drabbas). Zonen tas bort ur
#      Auto Scaling-gruppen, som flyttar alla servrar till den andra zonen.
#   2. Databasen: RDS Multi-AZ tvingas byta till standbyn i den andra
#      zonen (reboot med failover), precis som vid ett zonbortfall.
#   3. Sammanfattar: andel lyckade anrop, servrar per zon fore/efter
#      och databasens zon fore/efter.
#   4. Aterstaller gruppen till bada zonerna (ingen drift mot koden).
#
#   bash zon.sh          # zonen dar databasens primar ligger
#   bash zon.sh a|b      # valj zon sjalv
#
# Avgransning: en riktig zon kan inte stangas av. Load balancerns nod i
# zon a finns kvar under testet. I verkligheten tar AWS bort den ur DNS.
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"
cd "$(dirname "$0")" || exit 1
# shellcheck source=../parametrar/nordvik.env
source "../parametrar/nordvik.env"

ut() { aws cloudformation describe-stacks --stack-name "$PREFIX-$1" \
  --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text; }
ASG=$(ut webb AsgName); TG=$(ut webb TargetGroupArn); ALB_DNS=$(ut webb AlbDnsName)
SUB_A=$(ut natverk WebSubnetA); SUB_B=$(ut natverk WebSubnetB); DB_ID=$(ut data DbInstanceId)
asg() { aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "AutoScalingGroups[0].$1" --output text; }
per_zon() {  # friska servrar per zon
  local ids
  ids=$(aws elbv2 describe-target-health --target-group-arn "$TG" \
    --query "TargetHealthDescriptions[?TargetHealth.State=='healthy'].Target.Id" --output text)
  [ -z "$ids" ] && { echo "inga"; return; }
  # shellcheck disable=SC2086
  aws ec2 describe-instances --instance-ids $ids --query 'Reservations[].Instances[].Placement.AvailabilityZone' \
    --output text | tr '\t' '\n' | sort | uniq -c | awk '{printf "%s:%s ", $2, $1}'
}
rds() { aws rds describe-db-instances --db-instance-identifier "$DB_ID" --query "DBInstances[0].$1" --output text; }
DB_HOST=$(ut data DbEndpoint)
db_zon() {  # var primaren faktiskt ligger: endpointens DNS pekar alltid pa primaren.
            # RDS-falten AvailabilityZone/SecondaryAvailabilityZone uppdateras forst lang tid efter ett byte.
  local ip
  ip=$(getent hosts "$DB_HOST" | awk '{print $1; exit}')
  [ -z "$ip" ] && { echo "?"; return; }
  aws ec2 describe-network-interfaces --filters "Name=addresses.private-ip-address,Values=$ip" \
    --query 'NetworkInterfaces[0].AvailabilityZone' --output text
}

zon_for() { aws ec2 describe-subnets --subnet-ids "$1" --query 'Subnets[0].AvailabilityZone' --output text; }
ZON_A=$(zon_for "$SUB_A"); ZON_B=$(zon_for "$SUB_B")
DB_ZON=$(db_zon)
case "${1:-}" in
  a) BORT=a ;;
  b) BORT=b ;;
  "") if [ "$DB_ZON" = "$ZON_B" ]; then BORT=b; else BORT=a; fi ;;
  *) echo "Anvandning: bash zon.sh [a|b]"; exit 1 ;;
esac
if [ "$BORT" = a ]; then ZON_BORT=$ZON_A; ZON_KVAR=$ZON_B; SUB_KVAR=$SUB_B
else ZON_BORT=$ZON_B; ZON_KVAR=$ZON_A; SUB_KVAR=$SUB_A; fi
DESIRED=$(asg DesiredCapacity)
echo "Nordvik - zonbortfall ($ZON_BORT), $(date '+%Y-%m-%d %H:%M')"
echo "Fore: servrar per zon $(per_zon)| databasen primar i $DB_ZON (enligt DNS)"

LOGG=$(mktemp); KROPP=$(mktemp)
(
  while :; do
    KOD=$(curl -s --max-time 3 -o "$KROPP" -w '%{http_code}' "http://$ALB_DNS/?zon=test" 2>/dev/null) || true
    echo "$(date +%H:%M:%S) ${KOD:-000}" >> "$LOGG"
    sleep 2
  done
) &
ANROPARE=$!
# Avbryts testet (Ctrl+C) far gruppen anda tillbaka bada zonerna
ATERSTALLD=0
trap 'kill $ANROPARE 2>/dev/null; rm -f "$LOGG" "$KROPP"
      [ "$ATERSTALLD" = 1 ] || aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --vpc-zone-identifier "$SUB_A,$SUB_B"' EXIT
sleep 10

echo ""
echo "==> $(date +%H:%M:%S) Zon $ZON_BORT faller bort"
aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --vpc-zone-identifier "$SUB_KVAR"
echo "    webbservrarna: bara $ZON_KVAR far anvandas"
if [ "$(rds MultiAZ)" = True ]; then
  aws rds reboot-db-instance --db-instance-identifier "$DB_ID" --force-failover >/dev/null
  echo "    databasen: failover till standbyn i $ZON_KVAR startad"
else
  echo "    databasen: inte Multi-AZ, ingen failover (se dokumentationen)"
fi
T0=$(date +%s)

echo "==> Foljer forloppet (max 15 min)"
for _ in $(seq 1 90); do
  sleep 10
  NU=$(( $(date +%s) - T0 ))
  Z=$(per_zon); S=$(rds DBInstanceStatus)
  DBZ=$(db_zon)
  printf "    +%-5s servrar per zon: %-28s databas: %s i %s\n" "${NU}s" "$Z" "$S" "$DBZ"
  if [[ "$Z" != *"$ZON_BORT"* ]] && [[ "$Z" =~ :([0-9]+) ]] && [ "${BASH_REMATCH[1]}" -ge "$DESIRED" ] \
     && [ "$S" = available ] && { [ "$(rds MultiAZ)" != True ] || [ "$DBZ" = "$ZON_KVAR" ]; }; then
    break
  fi
done
sleep 10
kill $ANROPARE 2>/dev/null

TOTALT=$(wc -l < "$LOGG"); LYCKADE=$(grep -c ' 200$' "$LOGG")
echo ""
echo "==> Sammanfattning"
echo "    Anrop under testet: $TOTALT, lyckade (200): $LYCKADE, misslyckade: $((TOTALT - LYCKADE))"
if [ "$LYCKADE" -lt "$TOTALT" ]; then
  echo "    Misslyckade anrop (tid och kod):"
  grep -v ' 200$' "$LOGG" | sed 's/^/      /'
fi
echo "    Efter: servrar per zon $(per_zon)| databasen primar i $(db_zon) (enligt DNS)"
echo "    RDS egen handelselogg:"
aws rds describe-events --source-type db-instance --source-identifier "$DB_ID" --duration 30 \
  --query 'Events[].[Date,Message]' --output text | sed 's/^/      /' | tail -8

echo ""
echo "==> Aterstaller gruppen till bada zonerna (som i koden)"
aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --vpc-zone-identifier "$SUB_A,$SUB_B" && ATERSTALLD=1
echo "    Gruppen fordelar om servrarna over bada zonerna inom nagra minuter (AZ rebalance)."
echo "    Databasen stannar i sin nya zon, den gamla primaren ar nu standby."
