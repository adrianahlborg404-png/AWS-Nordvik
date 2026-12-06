#!/bin/bash
# =============================================================
# innehall.sh - Nordvik Fastigheter AB, hyresgastportal
# Kors PA EN WEBBSERVER (skickas dit av scripts/innehall.sh via SSM).
# Bygger portalens innehall med WP-CLI: sajtens namn, sidor, nyheter
# och startsida. Databasen och EFS ar gemensamma, sa en server racker.
# Kan koras om: sidor och inlagg uppdateras i stallet for att dubbleras.
# =============================================================
set -euo pipefail
shopt -s inherit_errexit   # fel inne i $(...) ska ocksa stoppa skriptet
cd "$(dirname "$0")"
chmod -R a+rX .

if [ ! -x /usr/local/bin/wp ]; then
  curl -fsSL -o /usr/local/bin/wp https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar
  chmod 755 /usr/local/bin/wp
fi
# WP-CLI kors som webbserverns anvandare, aldrig som root
w() { sudo -u apache env HOME=/tmp WP_CLI_CACHE_DIR=/tmp/wp-cli-cache \
        php /usr/local/bin/wp --path=/var/www/html "$@"; }

echo "WordPress $(w core version), tema: $(w theme list --status=active --field=name)"

# sida <slug> <titel> <fil> <ordning> [id att ateranvanda]  -> skriver ut sidans ID
sida() {
  local slug="$1" titel="$2" fil="$3" ordning="$4" id="${5:-}"
  [ -z "$id" ] && id=$(w post list --post_type=page --name="$slug" --field=ID --posts_per_page=1)
  if [ -n "$id" ] && w post exists "$id" >/dev/null 2>&1; then
    w post update "$id" "$fil" --post_title="$titel" --post_name="$slug" --menu_order="$ordning" \
      --post_status=publish --comment_status=closed >/dev/null
  else
    id=$(w post create "$fil" --post_type=page --post_title="$titel" --post_name="$slug" \
      --menu_order="$ordning" --post_status=publish --comment_status=closed --porcelain)
  fi
  [ -n "$id" ] || { echo "Sidan $slug kunde inte skapas" >&2; return 1; }
  echo "$id"
}
# inlagg <slug> <titel> <fil> <datum> [id att ateranvanda]
inlagg() {
  local slug="$1" titel="$2" fil="$3" datum="$4" id="${5:-}"
  [ -z "$id" ] && id=$(w post list --post_type=post --name="$slug" --field=ID --posts_per_page=1)
  if [ -n "$id" ] && w post exists "$id" >/dev/null 2>&1; then
    w post update "$id" "$fil" --post_title="$titel" --post_name="$slug" --post_date="$datum" \
      --post_status=publish --comment_status=closed >/dev/null
  else
    id=$(w post create "$fil" --post_title="$titel" --post_name="$slug" --post_date="$datum" \
      --post_status=publish --comment_status=closed --porcelain)
  fi
  echo "$id"
}

# Svenska for WordPress och temat (datum, "Sidan hittades inte", knappar i temat)
w language core install sv_SE --activate >/dev/null 2>&1 || echo "Svenska sprakfiler kunde inte hamtas, behaller engelska"
w language theme install --all sv_SE >/dev/null 2>&1 || true

# Sajten
w option update blogname "Nordvik Fastigheter" >/dev/null
w option update blogdescription "Hyresgästportalen" >/dev/null
w option update timezone_string "Europe/Stockholm" >/dev/null
w option update date_format "j F Y" >/dev/null
w option update default_comment_status closed >/dev/null

# Sidor. WordPress egen exempelsida (ID 2) och exempelinlagg (ID 1) ateranvands,
# sa att adresserna som last.sh anropar (/?page_id=2 och /?p=1) fortsatter att fungera.
START=$(sida start "Start" sidor/start.html 1)
BO=$(sida bo-hos-oss "Bo hos oss" sidor/bo-hos-oss.html 2)
FEL=$(sida felanmalan "Felanmälan" sidor/felanmalan.html 3 2)
NYHETER=$(sida nyheter "Nyheter" sidor/nyheter.html 4)
KONTAKT=$(sida kontakt "Kontakt" sidor/kontakt.html 5)
OM=$(sida om-portalen "Om portalen" sidor/om-portalen.html 6)
# Startsidan utan sidtitel ovanfor bilden (mallen finns i standardtemat Twenty Twenty-Five)
w post meta update "$START" _wp_page_template page-no-title >/dev/null 2>&1 || true

# Nyheter
I1=$(inlagg ny-hyresgastportal "Ny hyresgästportal för Nordviks hyresgäster" inlagg/1-ny-portal.html "2026-12-01 09:00:00" 1)
I2=$(inlagg hyran-januari "Hyran för januari – betala senast 30 december" inlagg/2-hyran-januari.html "2026-12-04 10:00:00")
I3=$(inlagg vattenavstangning-storgatan-12 "Vattenavstängning på Storgatan 12 den 14 januari" inlagg/3-vattenavstangning.html "2026-12-06 08:30:00")

# Startsida och nyhetssida
w option update show_on_front page >/dev/null
w option update page_on_front "$START" >/dev/null
w option update page_for_posts "$NYHETER" >/dev/null

echo "Sidor:   Start=$START  Bo hos oss=$BO  Felanmälan=$FEL  Nyheter=$NYHETER  Kontakt=$KONTAKT  Om portalen=$OM"
echo "Nyheter: $I1 $I2 $I3"
echo "Publicerade sidor: $(w post list --post_type=page --post_status=publish --format=count), inlägg: $(w post list --post_status=publish --format=count)"
w cache flush >/dev/null 2>&1 || true
