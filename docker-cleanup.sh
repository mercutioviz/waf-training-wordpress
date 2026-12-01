#!/bin/bash

# Docker Cleanup and Troubleshooting Script
# Use this if you run low on disk or inodes, or hit layer corruption.
#
# Cleanup levels are ordered by what they destroy, safest first. Levels 1 and 2
# cannot lose seeded content. Levels 3 and 4 can and will, so they offer to run
# ./backup-techgear.sh first.
#
# What actually consumes inodes here is IMAGES AND BUILD CACHE, not volumes:
# overlayfs stores every image layer as a full unpacked tree of small files, and
# each `docker compose build` of the nginx image leaves the previous layers
# dangling. The two volumes hold a few hundred MB across comparatively few
# files. Pruning volumes buys almost no inodes and costs all the seeded content,
# which is why level 1 is usually the one you want.

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

print_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

print_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

print_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

print_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$PROJECT_DIR"

echo "=========================================="
echo "Docker Cleanup & Troubleshooting"
echo "=========================================="
echo ""

# Check if running as root/sudo
if [ "$EUID" -ne 0 ]; then
    print_error "Please run with sudo"
    exit 1
fi

###############################################################################
# Report what is actually full before choosing a level
###############################################################################
print_info "Filesystem inode usage (this is what usually runs out first):"
df -i / | sed 's/^/    /'
echo ""
print_info "Filesystem disk usage:"
df -h / | sed 's/^/    /'
echo ""
print_info "Docker reclaimable space:"
docker system df 2>/dev/null | sed 's/^/    /' || print_warning "Docker daemon not responding"
echo ""

###############################################################################
# Helper: list the volumes a destructive level would destroy, and offer backup
###############################################################################
warn_about_volumes() {
    local vols
    vols=$(docker volume ls -q 2>/dev/null | grep -E 'wordpress_data|mysql_data' || true)

    if [ -n "$vols" ]; then
        echo ""
        print_error "The following volumes hold the seeded TechGear content and WILL BE DESTROYED:"
        echo "$vols" | sed 's/^/    /'
        echo ""
        print_warning "Rebuilding them from scratch takes ~45 minutes (setup.sh)."
        print_warning "Restoring from a backup takes about a minute."
        echo ""

        if [ -x "$PROJECT_DIR/backup-techgear.sh" ]; then
            read -p "Run ./backup-techgear.sh first? (yes/no): " do_backup
            if [ "$do_backup" = "yes" ]; then
                # Backups must be owned by the invoking user, not root, or the
                # restore script cannot read them without sudo.
                local run_as="${SUDO_USER:-root}"
                print_info "Running backup as $run_as..."
                if sudo -u "$run_as" "$PROJECT_DIR/backup-techgear.sh"; then
                    print_success "Backup complete - safe to proceed"
                else
                    print_error "Backup FAILED - aborting cleanup"
                    exit 1
                fi
            else
                print_warning "Proceeding with no backup."
            fi
        else
            print_warning "backup-techgear.sh not found or not executable - no backup taken."
        fi
    fi
}

###############################################################################
# Menu
###############################################################################
print_warning "Choose cleanup level:"
echo "1) Build cache + dangling images  - SAFE, reclaims most inodes, no data loss"
echo "2) Unused images and containers   - SAFE for data, forces image re-pull/rebuild"
echo "3) Full prune INCLUDING VOLUMES   - DESTROYS seeded content, affects all projects"
echo "4) Nuclear reset                  - DESTROYS everything Docker has, all projects"
echo ""
read -p "Enter choice [1-4]: " choice

case $choice in
    1)
        # Nothing here touches containers or volumes, so the lab can stay up.
        print_info "Pruning build cache and dangling images..."
        docker builder prune -af
        docker image prune -f
        print_success "Level 1 cleanup complete (containers and volumes untouched)"
        ;;
    2)
        print_warning "This removes stopped containers and every image not used by a container."
        print_warning "Named volumes survive, but removing containers de-references them -"
        print_warning "do NOT follow this with a volume prune."
        read -p "Are you sure? (yes/no): " confirm
        if [ "$confirm" != "yes" ]; then
            print_info "Cancelled"
            exit 0
        fi
        # `stop`, not `down`: down deletes the containers, which makes the named
        # volumes unreferenced and therefore eligible for any later volume prune.
        print_info "Stopping TechGear containers (not removing them)..."
        docker compose stop 2>/dev/null || true
        print_info "Pruning build cache, containers and unused images..."
        docker builder prune -af
        docker container prune -f
        docker image prune -a -f
        print_success "Level 2 cleanup complete (volumes preserved)"
        print_info "The locally built techgear/nginx-keylog image was removed."
        print_info "Bring the lab back with: docker compose up -d --build"
        ;;
    3)
        print_warning "This removes all unused containers, networks, images AND VOLUMES"
        warn_about_volumes
        read -p "Are you sure? (yes/no): " confirm
        if [ "$confirm" != "yes" ]; then
            print_info "Cancelled"
            exit 0
        fi
        print_info "Stopping and removing TechGear containers..."
        docker compose down 2>/dev/null || true
        print_info "Performing full cleanup..."
        docker system prune -a --volumes -f
        print_success "Full cleanup complete"
        ;;
    4)
        print_error "NUCLEAR OPTION: This will remove ALL Docker data"
        print_error "This includes images, containers, volumes, and networks for ALL projects"
        warn_about_volumes
        read -p "Type 'DELETE EVERYTHING' to confirm: " confirm
        if [ "$confirm" = "DELETE EVERYTHING" ]; then
            print_info "Stopping and removing TechGear containers..."
            docker compose down 2>/dev/null || true

            print_info "Stopping all Docker containers..."
            docker stop $(docker ps -aq) 2>/dev/null || true

            print_info "Removing all containers..."
            docker rm $(docker ps -aq) 2>/dev/null || true

            print_info "Removing all images..."
            docker rmi $(docker images -q) -f 2>/dev/null || true

            print_info "Removing all volumes..."
            docker volume rm $(docker volume ls -q) 2>/dev/null || true

            print_info "Removing all networks..."
            docker network rm $(docker network ls -q) 2>/dev/null || true

            print_info "Pruning system..."
            docker system prune -a --volumes -f

            print_success "Nuclear cleanup complete"
        else
            print_info "Cancelled"
            exit 0
        fi
        ;;
    *)
        print_error "Invalid choice"
        exit 1
        ;;
esac

# Check Docker daemon status
echo ""
print_info "Checking Docker daemon status..."
if systemctl is-active --quiet docker; then
    print_success "Docker daemon is running"
else
    print_warning "Docker daemon is not running, attempting to start..."
    systemctl start docker
    sleep 3
    if systemctl is-active --quiet docker; then
        print_success "Docker daemon started"
    else
        print_error "Failed to start Docker daemon"
        exit 1
    fi
fi

# Verify Docker is working
echo ""
print_info "Verifying Docker installation..."
if docker run --rm hello-world > /dev/null 2>&1; then
    print_success "Docker is working correctly"
else
    print_error "Docker verification failed"
    print_info "Try restarting Docker: sudo systemctl restart docker"
    exit 1
fi

echo ""
print_info "Inode usage after cleanup:"
df -i / | sed 's/^/    /'
echo ""

print_success "Cleanup complete! You can now try:"
echo "  cd $PROJECT_DIR"
if [ "$choice" = "3" ] || [ "$choice" = "4" ]; then
    echo "  docker compose up -d --build"
    echo "  ./restore-techgear.sh              # if you took a backup"
    echo "  docker compose exec wpcli bash /setup.sh   # otherwise, ~45 min"
else
    echo "  docker compose up -d --build"
fi
echo ""
