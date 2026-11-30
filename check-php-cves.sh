#!/bin/bash

# PHP November 2026 CVE Exposure Audit - TechGear Pro
#
# Tier 1: READ-ONLY. Makes no requests, changes no config, exploits nothing.
# It inspects the running containers and reports, per CVE, whether this lab
# actually meets the preconditions - because all seven of these are config-gated
# and the PHP version alone does not settle any of them.
#
# Covers the 2026-11-19 PHP security release (8.2.36 / 8.3.37 / 8.4.28 / 8.5.13):
#   CVE-2026-115560  session serializer mismatch -> RCE
#   CVE-2026-126714  partially overwritten session files ("phpAftershell") -> RCE
#   CVE-2026-129182  last_fatal_error_backtrace UAF          (8.5 only)
#   CVE-2026-129289  PHP-FPM request smuggling via unread body -> RCE
#   CVE-2026-129474  magic-method backtrace UAF              (8.5 only)
#   CVE-2026-129481  UAF after interrupted session shutdown
#   CVE-2026-129496  timezone cache UAF (NTS builds) -> RCE
#
# Status vocabulary:
#   IMPACTED        vulnerable version AND the preconditions are met here
#   CONFIG_GATED    vulnerable version, but a precondition is not met as shipped.
#                   One config change or one plugin away from IMPACTED.
#   NOT_IMPACTED    not reachable in this configuration
#   NOT_APPLICABLE  this PHP branch is not affected at all
#   UNKNOWN         could not determine (reason given)
#
# Exit: 0 = nothing IMPACTED, 1 = at least one IMPACTED, 2 = at least one UNKNOWN
#       (and none IMPACTED), 3 = usage/environment error.

set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

WP_SERVICE="${WP_SERVICE:-wordpress}"
NGINX_SERVICE="${NGINX_SERVICE:-nginx}"

declare -a CVE_IDS=()
declare -a CVE_TITLES=()
declare -a CVE_STATUSES=()
declare -a CVE_REASONS=()

impacted_count=0
unknown_count=0

print_info()  { echo -e "${YELLOW}[INFO]${NC} $1"; }
print_err()   { echo -e "${RED}[ERROR]${NC} $1"; }
print_head()  { echo -e "\n${CYAN}=== $1 ===${NC}"; }

record_cve() {
    CVE_IDS+=("$1")
    CVE_TITLES+=("$2")
    CVE_STATUSES+=("$3")
    CVE_REASONS+=("$4")
    case "$3" in
        IMPACTED) ((impacted_count++)) ;;
        UNKNOWN)  ((unknown_count++)) ;;
    esac
}

# ── Environment ──────────────────────────────────────────────────────
if ! command -v docker-compose >/dev/null 2>&1 && ! docker compose version >/dev/null 2>&1; then
    print_err "docker-compose not found. This audit inspects the lab's containers."
    exit 3
fi

DC="docker-compose"
command -v docker-compose >/dev/null 2>&1 || DC="docker compose"

echo "=========================================="
echo "PHP Nov-2026 CVE Exposure Audit"
echo "=========================================="
echo ""

if ! $DC exec -T "$WP_SERVICE" true >/dev/null 2>&1; then
    print_err "Cannot exec into the '$WP_SERVICE' service. Is the lab up?"
    print_err "Try: $DC up -d"
    exit 3
fi

# ── Collect facts ────────────────────────────────────────────────────
print_head "Collected facts"

PHP_VERSION=$($DC exec -T "$WP_SERVICE" php -r 'echo PHP_VERSION;' 2>/dev/null | tr -d '\r')
if [ -z "$PHP_VERSION" ]; then
    print_err "Could not read the PHP version from '$WP_SERVICE'."
    exit 3
fi

PHP_MAJOR=$(echo "$PHP_VERSION" | cut -d. -f1)
PHP_MINOR=$(echo "$PHP_VERSION" | cut -d. -f2)
PHP_PATCH=$(echo "$PHP_VERSION" | cut -d. -f3 | sed 's/[^0-9].*//')
PHP_BRANCH="${PHP_MAJOR}.${PHP_MINOR}"

# Fixed patch level for each still-supported branch (2026-11-19 release).
case "$PHP_BRANCH" in
    8.2) FIXED_PATCH=36 ;;
    8.3) FIXED_PATCH=37 ;;
    8.4) FIXED_PATCH=28 ;;
    8.5) FIXED_PATCH=13 ;;
    *)   FIXED_PATCH="" ;;
esac

if [ -z "$FIXED_PATCH" ]; then
    VERSION_VULN="unknown"
    VERSION_NOTE="branch $PHP_BRANCH is EOL or unrecognised - no fix published"
elif [ "$PHP_PATCH" -lt "$FIXED_PATCH" ]; then
    VERSION_VULN="yes"
    VERSION_NOTE="$PHP_VERSION < ${PHP_BRANCH}.${FIXED_PATCH}"
else
    VERSION_VULN="no"
    VERSION_NOTE="$PHP_VERSION >= ${PHP_BRANCH}.${FIXED_PATCH} (patched)"
fi

# php -i here is the CLI SAPI. Everything we read below lives in php.ini /
# conf.d, which both SAPIs share - but a php_value/php_admin_value in the FPM
# pool would override it for FPM only, so detect that and downgrade to UNKNOWN.
PHP_INI_DUMP=$($DC exec -T "$WP_SERVICE" php -i 2>/dev/null | tr -d '\r')

ini_val() {
    # Local value from `php -i` output ("name => local => master").
    echo "$PHP_INI_DUMP" | grep -E "^$1 =>" | head -1 | awk -F' => ' '{print $2}' | sed 's/[[:space:]]*$//'
}

SESS_SAVE_HANDLER=$(ini_val "session.save_handler")
SESS_SERIALIZER=$(ini_val "session.serialize_handler")
SESS_UPLOAD_PROGRESS=$(ini_val "session.upload_progress.enabled")
ERROR_LOG=$(ini_val "error_log")
THREAD_SAFETY=$(echo "$PHP_INI_DUMP" | grep -E "^Thread Safety" | awk -F' => ' '{print $2}')

POOL_OVERRIDES=$($DC exec -T "$WP_SERVICE" sh -c \
    'grep -hiE "^[[:space:]]*php_(admin_)?(value|flag)\[(session\.|error_log|date\.)" /usr/local/etc/php-fpm.d/*.conf 2>/dev/null' \
    2>/dev/null | tr -d '\r')

# nginx: `nginx -T` dumps the fully resolved config, which beats grepping the
# host files - it is what the running server actually loaded.
NGINX_CONF=$($DC exec -T "$NGINX_SERVICE" nginx -T 2>/dev/null | tr -d '\r')
if [ -z "$NGINX_CONF" ]; then
    KEEP_CONN="unknown"
else
    if echo "$NGINX_CONF" | grep -qE "^[[:space:]]*fastcgi_keep_conn[[:space:]]+on"; then
        KEEP_CONN="on"
    else
        KEEP_CONN="off"
    fi
fi

printf "  %-34s %s\n" "PHP version:"            "$PHP_VERSION ($VERSION_NOTE)"
printf "  %-34s %s\n" "Thread safety:"          "${THREAD_SAFETY:-unknown}"
printf "  %-34s %s\n" "session.save_handler:"   "${SESS_SAVE_HANDLER:-unknown}"
printf "  %-34s %s\n" "session.serialize_handler:" "${SESS_SERIALIZER:-unknown}"
printf "  %-34s %s\n" "session.upload_progress.enabled:" "${SESS_UPLOAD_PROGRESS:-unknown}"
printf "  %-34s %s\n" "error_log:"              "${ERROR_LOG:-unset}"
printf "  %-34s %s\n" "nginx fastcgi_keep_conn:" "$KEEP_CONN"

if [ -n "$POOL_OVERRIDES" ]; then
    echo ""
    print_info "FPM pool overrides found for audited settings - CLI values may not"
    print_info "reflect FPM. Affected CVEs are reported UNKNOWN:"
    echo "$POOL_OVERRIDES" | sed 's/^/      /'
fi

has_pool_override() { [ -n "$POOL_OVERRIDES" ] && echo "$POOL_OVERRIDES" | grep -qi "$1"; }

# ── Per-CVE evaluation ───────────────────────────────────────────────

# -- CVE-2026-129182 / CVE-2026-129474: PHP 8.5 only -------------------
for pair in "CVE-2026-129182|last_fatal_error_backtrace UAF after shutdown" \
            "CVE-2026-129474|Magic-method (__call) backtrace UAF"; do
    id="${pair%%|*}"; title="${pair##*|}"
    if [ "$PHP_BRANCH" != "8.5" ]; then
        record_cve "$id" "$title" "NOT_APPLICABLE" "affects PHP 8.5.0-8.5.12 only; this is $PHP_BRANCH"
    elif [ "$VERSION_VULN" = "yes" ]; then
        record_cve "$id" "$title" "IMPACTED" \
            "$VERSION_NOTE; mitigate with fatal_error_backtraces=0 + zend.exception_ignore_args=1"
    else
        record_cve "$id" "$title" "NOT_IMPACTED" "$VERSION_NOTE"
    fi
done

# -- CVE-2026-115560: session serializer mismatch ----------------------
# Needs upload_progress enabled AND a writer using php_binary/php_serialize
# whose data is read back by a component using the `php` serializer.
if [ "$VERSION_VULN" = "no" ]; then
    record_cve "CVE-2026-115560" "Session serializer mismatch -> RCE" "NOT_IMPACTED" "$VERSION_NOTE"
elif has_pool_override "session\."; then
    record_cve "CVE-2026-115560" "Session serializer mismatch -> RCE" "UNKNOWN" \
        "FPM pool overrides session settings; audit the pool config directly"
elif [ "$SESS_UPLOAD_PROGRESS" = "Off" ] || [ "$SESS_UPLOAD_PROGRESS" = "0" ]; then
    record_cve "CVE-2026-115560" "Session serializer mismatch -> RCE" "NOT_IMPACTED" \
        "session.upload_progress.enabled is off - the injection vector is closed"
elif [ "$SESS_SERIALIZER" = "php_binary" ] || [ "$SESS_SERIALIZER" = "php_serialize" ]; then
    record_cve "CVE-2026-115560" "Session serializer mismatch -> RCE" "IMPACTED" \
        "upload_progress on AND serializer is $SESS_SERIALIZER - any reader using 'php' completes the mismatch"
else
    record_cve "CVE-2026-115560" "Session serializer mismatch -> RCE" "CONFIG_GATED" \
        "upload_progress on, but serializer is uniformly '$SESS_SERIALIZER'; one ini_set() or a second app on the same session store creates the mismatch"
fi

# -- CVE-2026-126714: partially overwritten session files --------------
# Needs the files handler plus an app path that stores untrusted data in
# NATIVE php sessions. WP core and WooCommerce both avoid them (Woo uses its
# own DB table), so by default nothing writes a session worth corrupting.
if [ "$VERSION_VULN" = "no" ]; then
    record_cve "CVE-2026-126714" "Partially overwritten session files (phpAftershell)" "NOT_IMPACTED" "$VERSION_NOTE"
elif has_pool_override "session\."; then
    record_cve "CVE-2026-126714" "Partially overwritten session files (phpAftershell)" "UNKNOWN" \
        "FPM pool overrides session settings; audit the pool config directly"
elif [ "$SESS_SAVE_HANDLER" != "files" ]; then
    record_cve "CVE-2026-126714" "Partially overwritten session files (phpAftershell)" "NOT_IMPACTED" \
        "save_handler is '$SESS_SAVE_HANDLER', not 'files' - the partial-write bug is in the files handler"
else
    record_cve "CVE-2026-126714" "Partially overwritten session files (phpAftershell)" "CONFIG_GATED" \
        "files handler + upload_progress=$SESS_UPLOAD_PROGRESS, but no WP/Woo code path uses native PHP sessions; a plugin calling session_start() would change this"
fi

# -- CVE-2026-129289: PHP-FPM request smuggling ------------------------
if [ "$VERSION_VULN" = "no" ]; then
    record_cve "CVE-2026-129289" "PHP-FPM request smuggling -> RCE" "NOT_IMPACTED" "$VERSION_NOTE"
elif [ "$KEEP_CONN" = "unknown" ]; then
    record_cve "CVE-2026-129289" "PHP-FPM request smuggling -> RCE" "UNKNOWN" \
        "could not read nginx config via 'nginx -T' in the '$NGINX_SERVICE' service"
elif [ "$KEEP_CONN" = "on" ]; then
    record_cve "CVE-2026-129289" "PHP-FPM request smuggling -> RCE" "IMPACTED" \
        "fastcgi_keep_conn is ON - backend connection reuse satisfies the precondition"
else
    record_cve "CVE-2026-129289" "PHP-FPM request smuggling -> RCE" "NOT_IMPACTED" \
        "fastcgi_keep_conn is off (nginx default) - no backend connection reuse to smuggle into"
fi

# -- CVE-2026-129481: UAF after interrupted session shutdown -----------
if [ "$VERSION_VULN" = "no" ]; then
    record_cve "CVE-2026-129481" "UAF after interrupted session shutdown" "NOT_IMPACTED" "$VERSION_NOTE"
else
    record_cve "CVE-2026-129481" "UAF after interrupted session shutdown" "CONFIG_GATED" \
        "vulnerable version, but needs a fatal error inside a session cleanup callback (user stream wrapper) - no such code here"
fi

# -- CVE-2026-129496: timezone cache UAF (NTS only) --------------------
# Needs a startup diagnostic written through a FILE-BASED error log. This lab
# logs to /dev/stderr, which is a pipe to the container log, not a regular file.
if [ "$VERSION_VULN" = "no" ]; then
    record_cve "CVE-2026-129496" "Timezone cache UAF -> RCE" "NOT_IMPACTED" "$VERSION_NOTE"
elif [ "$THREAD_SAFETY" = "enabled" ]; then
    record_cve "CVE-2026-129496" "Timezone cache UAF -> RCE" "NOT_IMPACTED" \
        "ZTS build - the advisory scopes this to non-thread-safe builds"
elif has_pool_override "error_log"; then
    record_cve "CVE-2026-129496" "Timezone cache UAF -> RCE" "UNKNOWN" \
        "FPM pool overrides error_log; audit the pool config directly"
elif [ -z "$ERROR_LOG" ] || [ "$ERROR_LOG" = "no value" ] || \
     echo "$ERROR_LOG" | grep -qE "^(syslog|/dev/std(err|out)|/proc/self/fd/)"; then
    record_cve "CVE-2026-129496" "Timezone cache UAF -> RCE" "NOT_IMPACTED" \
        "error_log='${ERROR_LOG:-unset}' is not a regular file - the startup diagnostic path that seeds the stale cache needs file-based logging"
else
    record_cve "CVE-2026-129496" "Timezone cache UAF -> RCE" "CONFIG_GATED" \
        "NTS build with file-based error_log='$ERROR_LOG'; becomes reachable only if a startup diagnostic is actually emitted (check for INI errors at FPM start)"
fi

# ── Report ───────────────────────────────────────────────────────────
print_head "Per-CVE result"
echo ""
printf "%-18s %-48s %-15s\n" "CVE" "SUMMARY" "STATUS"
printf "%-18s %-48s %-15s\n" "$(printf '%0.s─' {1..18})" "$(printf '%0.s─' {1..48})" "$(printf '%0.s─' {1..15})"

for i in "${!CVE_IDS[@]}"; do
    title="${CVE_TITLES[$i]}"
    [ ${#title} -gt 46 ] && title="${title:0:43}..."
    case "${CVE_STATUSES[$i]}" in
        IMPACTED)       color="$RED" ;;
        CONFIG_GATED)   color="$YELLOW" ;;
        NOT_IMPACTED)   color="$GREEN" ;;
        NOT_APPLICABLE) color="$BLUE" ;;
        *)              color="$YELLOW" ;;
    esac
    printf "%-18s %-48s ${color}%-15s${NC}\n" "${CVE_IDS[$i]}" "$title" "${CVE_STATUSES[$i]}"
done

echo ""
print_head "Reasoning"
for i in "${!CVE_IDS[@]}"; do
    echo -e "  ${CVE_IDS[$i]} ${CYAN}[${CVE_STATUSES[$i]}]${NC}"
    echo "      ${CVE_REASONS[$i]}"
done

echo ""
echo "=========================================="
if [ "$impacted_count" -gt 0 ]; then
    echo -e "${RED}$impacted_count CVE(s) IMPACTED in this configuration.${NC}"
elif [ "$unknown_count" -gt 0 ]; then
    echo -e "${YELLOW}Nothing IMPACTED, but $unknown_count CVE(s) could not be determined.${NC}"
else
    echo -e "${GREEN}No CVE is IMPACTED in this configuration.${NC}"
fi
echo ""
echo "Remember what CONFIG_GATED means: the vulnerable code is present and the"
echo "only thing standing between you and IMPACTED is a config value or a plugin."
echo "The fix is the upgrade, not the gate:"
echo ""
echo "    $DC pull wordpress wpcli && $DC up -d wordpress wpcli"
echo ""
echo "Then re-run this audit to confirm the version check flips to NOT_IMPACTED."
echo "=========================================="

if [ "$impacted_count" -gt 0 ]; then exit 1; fi
if [ "$unknown_count" -gt 0 ]; then exit 2; fi
exit 0
