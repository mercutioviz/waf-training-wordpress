#!/usr/bin/env bash
#
# Back up the TechGear lab's seeded content.
#
# Captures the two things that are expensive to rebuild:
#
#   db.sql.gz          logical mysqldump of the wordpress database
#   wp-content.tar.gz  plugins, themes and uploads (16 plugins, 49 product images)
#
# WordPress core is deliberately NOT captured - the wordpress:fpm image
# reinstalls it on first boot, and a raw copy of the mysql data directory is
# fragile across MySQL versions. A full setup.sh re-provision takes ~45 minutes;
# restoring one of these sets takes about a minute. See restore-techgear.sh.
#
# Usage:
#   ./backup-techgear.sh            # create a new backup set
#   ./backup-techgear.sh --list     # show existing sets, newest first
#
# Env overrides: BACKUP_DIR (default ./backups), KEEP (default 5, 0 = keep all)

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

BACKUP_DIR="${BACKUP_DIR:-./backups}"
KEEP="${KEEP:-5}"
HELPER_IMAGE="${HELPER_IMAGE:-alpine:3.20}"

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
# --list
###############################################################################
list_sets() {
    if [ ! -d "$BACKUP_DIR" ] || [ -z "$(ls -A "$BACKUP_DIR" 2>/dev/null)" ]; then
        print_info "No backups in $BACKUP_DIR"
        return 0
    fi
    echo "Backup sets in $BACKUP_DIR (newest first):"
    echo ""
    local set_dir
    for set_dir in $(ls -1dr "$BACKUP_DIR"/techgear-* 2>/dev/null); do
        [ -d "$set_dir" ] || continue
        local size posts created
        size=$(du -sh "$set_dir" | cut -f1)
        if [ -f "$set_dir/manifest.json" ]; then
            posts=$(jq -r '.wp_posts // "?"' "$set_dir/manifest.json" 2>/dev/null)
            created=$(jq -r '.created_utc // "?"' "$set_dir/manifest.json" 2>/dev/null)
        else
            posts="?"; created="?"
            fi
        printf "  %-34s %6s  %s posts  %s\n" \
            "$(basename "$set_dir")" "$size" "$posts" "$created"
    done
    echo ""
    echo "Restore with: ./restore-techgear.sh <set-name>"
}

if [ "${1:-}" = "--list" ] || [ "${1:-}" = "-l" ]; then
    list_sets
    exit 0
fi

###############################################################################
# Resolve configuration out of docker-compose.yml
###############################################################################
command -v jq >/dev/null 2>&1 || { print_error "jq is required but not installed"; exit 1; }

print_info "Reading compose configuration..."
COMPOSE_JSON=$(docker compose config --format json 2>/dev/null) || {
    print_error "docker compose config failed - are you in the project directory?"
    exit 1
}

WP_VOLUME=$(echo "$COMPOSE_JSON" | jq -r '.volumes.wordpress_data.name')
DB_NAME=$(echo "$COMPOSE_JSON"   | jq -r '.services.db.environment.MYSQL_DATABASE')
DB_ROOT_PW=$(echo "$COMPOSE_JSON"| jq -r '.services.db.environment.MYSQL_ROOT_PASSWORD')

if [ -z "$WP_VOLUME" ] || [ "$WP_VOLUME" = "null" ]; then
    print_error "Could not resolve the wordpress_data volume name"
    exit 1
fi

# The db service has to be up for a logical dump. Everything else can be down.
if ! docker compose ps --services --filter status=running 2>/dev/null | grep -qx db; then
    print_error "The 'db' service is not running - a logical dump needs it up."
    echo "  Start it with: docker compose up -d db"
    exit 1
fi

###############################################################################
# Create the set
###############################################################################
TS=$(date +%Y%m%d-%H%M%S)
SET_NAME="techgear-$TS"
SET_DIR="$BACKUP_DIR/$SET_NAME"
WORK_DIR="$SET_DIR.partial"

# Never leave a half-written set lying around to be restored from later.
cleanup_partial() {
    if [ -d "$WORK_DIR" ]; then
        print_error "Backup failed - removing partial set"
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup_partial ERR INT TERM

mkdir -p "$WORK_DIR"

echo ""
echo "=========================================="
echo "TechGear Backup"
echo "=========================================="
print_info "Set:       $SET_NAME"
print_info "Volume:    $WP_VOLUME"
print_info "Database:  $DB_NAME"
echo ""

# --- 1. Database -------------------------------------------------------------
# --single-transaction keeps this non-blocking on InnoDB; --no-tablespaces
# avoids needing the PROCESS privilege on MySQL 8.
print_info "Dumping database..."
docker compose exec -T db mysqldump \
    -uroot -p"$DB_ROOT_PW" \
    --single-transaction \
    --no-tablespaces \
    --routines \
    --events \
    "$DB_NAME" 2>/dev/null | gzip > "$WORK_DIR/db.sql.gz"

if [ ! -s "$WORK_DIR/db.sql.gz" ]; then
    print_error "Database dump is empty"
    exit 1
fi
print_success "Database dumped ($(du -h "$WORK_DIR/db.sql.gz" | cut -f1))"

# --- 2. wp-content -----------------------------------------------------------
# Read the volume through a throwaway container so this works whether or not
# the wordpress service is running. Mounted :ro so a bug here cannot write.
print_info "Archiving wp-content..."
docker run --rm \
    -v "$WP_VOLUME":/src:ro \
    -v "$(cd "$WORK_DIR" && pwd)":/dst \
    "$HELPER_IMAGE" \
    tar czf /dst/wp-content.tar.gz -C /src wp-content

if [ ! -s "$WORK_DIR/wp-content.tar.gz" ]; then
    print_error "wp-content archive is empty"
    exit 1
fi
print_success "wp-content archived ($(du -h "$WORK_DIR/wp-content.tar.gz" | cut -f1))"

# --- 3. Manifest -------------------------------------------------------------
print_info "Writing manifest..."

POST_COUNT=$(docker compose exec -T db mysql -uroot -p"$DB_ROOT_PW" "$DB_NAME" \
    -sN -e "select count(*) from wp_posts;" 2>/dev/null | tr -d '\r' || echo "0")
PLUGIN_COUNT=$(docker run --rm -v "$WP_VOLUME":/src:ro "$HELPER_IMAGE" \
    sh -c 'ls -1 /src/wp-content/plugins 2>/dev/null | wc -l' || echo "0")

jq -n \
    --arg set "$SET_NAME" \
    --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg host "$(hostname)" \
    --arg git "$(git rev-parse --short HEAD 2>/dev/null || echo unknown)" \
    --arg dirty "$(git status --porcelain 2>/dev/null | head -c1 | grep -q . && echo yes || echo no)" \
    --arg volume "$WP_VOLUME" \
    --arg db "$DB_NAME" \
    --arg posts "$POST_COUNT" \
    --arg plugins "$PLUGIN_COUNT" \
    --arg db_sha "$(sha256sum "$WORK_DIR/db.sql.gz" | cut -d' ' -f1)" \
    --arg content_sha "$(sha256sum "$WORK_DIR/wp-content.tar.gz" | cut -d' ' -f1)" \
    '{
        set: $set, created_utc: $created, hostname: $host,
        git_commit: $git, git_dirty: $dirty,
        wordpress_volume: $volume, database: $db,
        wp_posts: ($posts|tonumber? // 0),
        plugin_dirs: ($plugins|tonumber? // 0),
        files: {
            "db.sql.gz": { sha256: $db_sha },
            "wp-content.tar.gz": { sha256: $content_sha }
        }
    }' > "$WORK_DIR/manifest.json"

# --- 4. Publish atomically ---------------------------------------------------
mv "$WORK_DIR" "$SET_DIR"
trap - ERR INT TERM

print_success "Backup complete: $SET_DIR ($(du -sh "$SET_DIR" | cut -f1))"

###############################################################################
# Retention
###############################################################################
if [ "$KEEP" -gt 0 ]; then
    mapfile -t sets < <(ls -1dr "$BACKUP_DIR"/techgear-* 2>/dev/null || true)
    if [ "${#sets[@]}" -gt "$KEEP" ]; then
        echo ""
        print_info "Retention: keeping newest $KEEP of ${#sets[@]} sets"
        for old in "${sets[@]:$KEEP}"; do
            print_warning "Removing old set $(basename "$old")"
            rm -rf "$old"
        done
    fi
fi

echo ""
print_info "Contents: $POST_COUNT posts, $PLUGIN_COUNT plugin directories"
print_info "Restore with: ./restore-techgear.sh $SET_NAME"
echo ""
