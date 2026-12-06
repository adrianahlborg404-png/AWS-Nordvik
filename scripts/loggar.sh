#!/bin/bash
# =============================================================
# loggar.sh - Nordvik Fastigheter AB, hyresgastportal
# Kor de sparade fragorna i CloudWatch Logs Insights och skriver ut
# svaren. Samma fragor finns i konsolen under Logs Insights -> Saved.
#
#   bash loggar.sh          # senaste 60 minuterna
#   bash loggar.sh 180
# =============================================================
set -uo pipefail
export AWS_DEFAULT_REGION="eu-north-1"
export TZ="Europe/Stockholm"
cd "$(dirname "$0")" || exit 1
# shellcheck source=../parametrar/nordvik.env
source "../parametrar/nordvik.env"
MIN="${1:-60}"

fraga() {  # rubrik loggrupper(kommaseparerade) fraga
  local id s grupper
  IFS=',' read -r -a grupper <<<"$2"
  echo ""
  echo "==> $1 (senaste $MIN min)"
  id=$(aws logs start-query --log-group-names "${grupper[@]}" --start-time $(( $(date +%s) - MIN * 60 )) \
    --end-time "$(date +%s)" --query-string "$3" --query queryId --output text)
  for _ in $(seq 1 30); do
    s=$(aws logs get-query-results --query-id "$id" --query status --output text)
    [ "$s" = Complete ] && break; sleep 2
  done
  aws logs get-query-results --query-id "$id" --output json \
    | jq -r '.results[] | map(select(.field != "@ptr") | "\(.field)=\(.value)") | join("  ")' | sed 's/^/    /'
}

# De sparade fragorna heter "<prefix>/...". AWS tillater inte att prefixet
# slutar med "/", sa vi hamtar pa "<prefix>" och filtrerar sedan med jq.
DEF=$(aws logs describe-query-definitions --query-definition-name-prefix "$PREFIX" --output json) || exit 1
ANTAL=$(jq --arg p "$PREFIX/" '[.queryDefinitions[] | select(.name | startswith($p))] | length' <<<"$DEF")
[ "$ANTAL" -gt 0 ] || { echo "Inga sparade fragor for $PREFIX. Kor deploy.sh forst."; exit 1; }
echo "Nordvik - $ANTAL sparade loggfragor i Logs Insights"
for i in $(seq 0 $((ANTAL - 1))); do
  Q=$(jq -c --arg p "$PREFIX/" "[.queryDefinitions[] | select(.name | startswith(\$p))] | sort_by(.name) | .[$i]" <<<"$DEF")
  fraga "$(jq -r .name <<<"$Q")" "$(jq -r '.logGroupNames | join(",")' <<<"$Q")" "$(jq -r .queryString <<<"$Q")"
done
