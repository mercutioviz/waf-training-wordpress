#!/usr/bin/env bash
#
# Restore a TechGear backup set created by backup-techgear.sh.
#
# Replaces the wordpress database and wp-content with the contents of the set,
# then re-runs the two setup.sh steps that live in wp-config.php rather than in
# the database. Takes about a minute, against ~45 for a full re-provision.
#
# Usage:
#   ./restore-techgear.sh                      # restore the newest set
#   ./restore-techgear.sh techgear-20261130-1412
#   ./restore-techgear.sh --list
#   ./restore-techgear.sh --yes <set>          # skip the confirmation prompt
#
# Env overrides: BACKUP_DIR (default ./backups)

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

BACKUP_DIR="${BACKUP_DIR:-./backups}"
HELPER_IMAGE="${HELPER_IMAGE:-alpine:3.20}"
ASSUME_YES=0

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

print_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
print_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
print_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
print_error()   { echo -e "${RED}[ERROR]${NC} $1"; }

###############################################################################
# Arguments
###############################################################################
SET_ARG=""
while [ $# -gt 0 ]; do
    case "$1" in
        --list|-l)
            exec ./backup-techgear.sh --list
            ;;
        --yes|-y)
            ASSUME_YES=1
            ;;
        -*)
            print_error "Unknown option: $1"
            echo "Usage: $0 [--yes] [--list] [set-name]"
            exit 1
            ;;
        *)
            SET_ARG="$1"
            ;;
    esac
    shift
done

command -v jq >/dev/null 2>&1 || { print_error "jq is required but not installed"; exit 1; }

# Resolve the set: explicit name, explicit path, or newest.
if [ -n "$SET_ARG" ]; then
    if [ -d "$SET_ARG" ]; then
        SET_DIR="$SET_ARG"
    elif [ -d "$BACKUP_DIR/$SET_ARG" ]; then
        SET_DIR="$BACKUP_DIR/$SET_ARG"
    else
        print_error "No such backup set: $SET_ARG"
        ./backup-techgear.sh --list
        exit 1
    fi
else
    SET_DIR=$(ls -1dr "$BACKUP_DIR"/techgear-* 2>/dev/null | head -1 || true)
    if [ -z "$SET_DIR" ]; then
        print_error "No backup sets found in $BACKUP_DIR"
        exit 1
    fi
    print_info "No set given - using the newest"
fi

SET_NAME=$(basename "$SET_DIR")

for f in db.sql.gz wp-content.tar.gz; do
    [ -s "$SET_DIR/$f" ] || { print_error "$SET_DIR/$f is missing or empty"; exit 1; }
done

###############################################################################
# Verify integrity before touching anything
###############################################################################
if [ -f "$SET_DIR/manifest.json" ]; then
    print_info "Verifying checksums..."
    for f in db.sql.gz wp-content.tar.gz; do
        want=$(jq -r --arg f "$f" '.files[$f].sha256 // empty' "$SET_DIR/manifest.json")
        [ -n "$want" ] || continue
        have=$(sha256sum "$SET_DIR/$f" | cut -d' ' -f1)
        if [ "$want" != "$have" ]; then
            print_error "Checksum mismatch on $f - this set is corrupt, refusing to restore"
            exit 1
        fi
    done
    print_success "Checksums verified"
else
    print_warning "No manifest.json in this set - skipping integrity check"
fi

###############################################################################
# Resolve configuration
###############################################################################
COMPOSE_JSON=$(docker compose config --format json 2>/dev/null) || {
    print_error "docker compose config failed - are you in the project directory?"
    exit 1
}

WP_VOLUME=$(echo "$COMPOSE_JSON" | jq -r '.volumes.wordpress_data.name')
DB_NAME=$(echo "$COMPOSE_JSON"   | jq -r '.services.db.environment.MYSQL_DATABASE')
DB_USER=$(echo "$COMPOSE_JSON"   | jq -r '.services.db.environment.MYSQL_USER')
DB_ROOT_PW=$(echo "$COMPOSE_JSON"| jq -r '.services.db.environment.MYSQL_ROOT_PASSWORD')

###############################################################################
# Confirm - this is destructive
###############################################################################
echo ""
echo "=========================================="
echo "TechGear Restore"
echo "=========================================="
if [ -f "$SET_DIR/manifest.json" ]; then
    jq -r '"  Set:      \(.set)\n  Created:  \(.created_utc)\n  Commit:   \(.git_commit)\n  Contents: \(.wp_posts) posts, \(.plugin_dirs) plugin directories"' \
        "$SET_DIR/manifest.json"
else
    echo "  Set: $SET_NAME"
fi
echo ""
print_warning "This REPLACES the current database '$DB_NAME' and wp-content."
print_warning "Anything seeded or changed since this backup is lost."
echo ""

if [ "$ASSUME_YES" -ne 1 ]; then
    read -r -p "Type 'restore' to continue: " confirm
    if [ "$confirm" != "restore" ]; then
        print_info "Cancelled - nothing was changed"
        exit 0
    fi
fi

###############################################################################
# Restore
###############################################################################
print_info "Ensuring the database is up..."
docker compose up -d db >/dev/null 2>&1

# Wait for mysqld to accept connections - a cold start takes a while.
for _ in $(seq 1 60); do
    if docker compose exec -T db mysqladmin ping -uroot -p"$DB_ROOT_PW" >/dev/null 2>&1; then
        break
    fi
    sleep 2
done
if ! docker compose exec -T db mysqladmin ping -uroot -p"$DB_ROOT_PW" >/dev/null 2>&1; then
    print_error "Database did not become ready"
    exit 1
fi

# Take the site offline so nothing serves a half-restored tree.
print_info "Stopping nginx and wordpress..."
docker compose stop nginx wordpress >/dev/null 2>&1 || true

# --- 1. Database -------------------------------------------------------------
# Drop and recreate rather than relying on the dump's DROP TABLE statements:
# that way tables which exist now but not in the backup do not survive.
print_info "Restoring database..."
docker compose exec -T db mysql -uroot -p"$DB_ROOT_PW" -e \
    "drop database if exists \`$DB_NAME\`;
     create database \`$DB_NAME\` character set utf8mb4 collate utf8mb4_unicode_ci;
     grant all privileges on \`$DB_NAME\`.* to '$DB_USER'@'%';
     flush privileges;" 2>/dev/null

gunzip -c "$SET_DIR/db.sql.gz" | \
    docker compose exec -T db mysql -uroot -p"$DB_ROOT_PW" "$DB_NAME" 2>/dev/null

RESTORED_POSTS=$(docker compose exec -T db mysql -uroot -p"$DB_ROOT_PW" "$DB_NAME" \
    -sN -e "select count(*) from wp_posts;" 2>/dev/null | tr -d '\r')
print_success "Database restored ($RESTORED_POSTS posts)"

# --- 2. wp-content -----------------------------------------------------------
# tar runs as root inside the helper so uid/gid from the archive are preserved;
# WordPress needs these owned by www-data (33).
print_info "Restoring wp-content..."
docker run --rm \
    -v "$WP_VOLUME":/dst \
    -v "$(cd "$SET_DIR" && pwd)":/src:ro \
    "$HELPER_IMAGE" \
    sh -c 'rm -rf /dst/wp-content && tar xzf /src/wp-content.tar.gz -C /dst'

PLUGIN_COUNT=$(docker run --rm -v "$WP_VOLUME":/src:ro "$HELPER_IMAGE" \
    sh -c 'ls -1 /src/wp-content/plugins 2>/dev/null | wc -l')
print_success "wp-content restored ($PLUGIN_COUNT plugin directories)"

# WordPress core is not in the backup - the image installs it on first boot.
if ! docker run --rm -v "$WP_VOLUME":/src:ro "$HELPER_IMAGE" \
        test -f /src/wp-settings.php 2>/dev/null; then
    print_warning "WordPress core is missing from the volume."
    print_warning "It is restored by the wordpress image on boot - starting it now."
fi

# --- 3. Bring the site back --------------------------------------------------
print_info "Starting wordpress and nginx..."
docker compose up -d >/dev/null 2>&1

# Give PHP-FPM a moment before driving wp-cli against it.
for _ in $(seq 1 30); do
    if docker compose exec -T wpcli wp core is-installed >/dev/null 2>&1; then
        break
    fi
    sleep 2
done

# --- 4. Re-apply the steps that live outside the database --------------------
# A fresh wordpress:fpm boot writes a stock wp-config.php without the dynamic
# $_SERVER['HTTPS'] computation, which breaks the scheme chain until this runs.
print_info "Re-applying wp-config constants and permalinks..."
if docker compose exec -T wpcli bash /setup.sh \
        configure_wordpress_constants configure_permalinks; then
    print_success "Configuration re-applied"
else
    print_warning "setup.sh reported a failure - check the output above"
    print_warning "Re-run manually: docker compose exec wpcli bash /setup.sh configure_wordpress_constants configure_permalinks"
fi

docker compose exec -T wpcli wp cache flush >/dev/null 2>&1 || true

###############################################################################
# Report
###############################################################################
echo ""
HTTP_CODE=$(curl -s -o /dev/null -w '%{http_code}' -L http://localhost:8080 || echo "000")
HTTPS_CODE=$(curl -sk -o /dev/null -w '%{http_code}' -L https://localhost:8443 || echo "000")

print_info "http://localhost:8080  -> HTTP $HTTP_CODE"
print_info "https://localhost:8443 -> HTTP $HTTPS_CODE"

if [ "$HTTP_CODE" = "200" ] && [ "$HTTPS_CODE" = "200" ]; then
    print_success "Restore complete - site is serving on both schemes"
else
    print_warning "Site is not returning 200 on both schemes yet."
    print_warning "Give it a few seconds, then try ./diagnose-wordpress.sh or ./debug-503.sh"
fi
echo ""
