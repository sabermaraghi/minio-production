#!/usr/bin/env bash
# ==============================================================================
# MinIO Cluster -- Phase 1: Disk Preparation
# Run this on ALL 4 nodes: minio-01, minio-02, minio-03, minio-04
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
step()  { echo -e "\n${BLUE}== $* ${NC}"; }

# -- Config --------------------------------------------------------------------
DISK="/dev/vdb"
MOUNT_POINT="/data/minio"
FS_TYPE="xfs"

# -- Root check ----------------------------------------------------------------
[[ $EUID -ne 0 ]] && err "Run as root: sudo bash $0"

step "Checking disk $DISK"
if ! lsblk "$DISK" &>/dev/null; then
  err "Disk $DISK not found! Available disks:"
  lsblk -d -o NAME,SIZE,TYPE
fi

DISK_SIZE=$(lsblk -d -o SIZE --noheadings "$DISK" | tr -d ' ')
info "Found disk: $DISK ($DISK_SIZE)"

# -- Already mounted? ----------------------------------------------------------
if mountpoint -q "$MOUNT_POINT" 2>/dev/null; then
  warn "$MOUNT_POINT is already mounted. Skipping disk setup."
  df -h "$MOUNT_POINT"
  exit 0
fi

# -- Already formatted? --------------------------------------------------------
if lsblk -f "$DISK" | grep -q "xfs"; then
  warn "$DISK already has an XFS filesystem. Skipping format."
  SKIP_FORMAT=true
else
  SKIP_FORMAT=false
fi

# -- Format --------------------------------------------------------------------
step "Formatting disk"
if [[ "$SKIP_FORMAT" == "false" ]]; then
  warn "This will WIPE all data on $DISK!"
  read -rp "Continue? [yes/no]: " CONFIRM
  [[ "$CONFIRM" != "yes" ]] && err "Aborted by user."

  info "Wiping existing signatures..."
  wipefs -a "$DISK"

  info "Formatting $DISK as XFS..."
  mkfs.xfs -f \
    -L minio-data \
    -d agcount=4 \
    -i size=512 \
    "$DISK"
  info "Format complete."
else
  info "Skipping format (filesystem already exists)."
fi

# -- Mount ---------------------------------------------------------------------
step "Setting up mount point"
mkdir -p "$MOUNT_POINT"

UUID=$(blkid -s UUID -o value "$DISK")
info "Disk UUID: $UUID"

if ! grep -q "$UUID" /etc/fstab; then
  echo "UUID=$UUID  $MOUNT_POINT  $FS_TYPE  defaults,noatime,nodiratime  0 2" >> /etc/fstab
  info "Added to /etc/fstab"
else
  warn "Already in /etc/fstab, skipping."
fi

systemctl daemon-reload
mount -a
info "Mounted $DISK at $MOUNT_POINT"

# -- Create minio user ---------------------------------------------------------
step "Setting permissions"
if ! id minio &>/dev/null; then
  useradd -r -s /sbin/nologin -d /var/lib/minio minio
  info "Created minio system user"
else
  warn "User minio already exists, skipping."
fi

chown -R minio:minio "$MOUNT_POINT"
chmod 750 "$MOUNT_POINT"
info "Permissions set: minio:minio on $MOUNT_POINT"

# -- Verify --------------------------------------------------------------------
step "Verification"
df -h "$MOUNT_POINT"
echo ""
info "Phase 1 complete on $(hostname) -- $(date)"
info "  Disk: $DISK ($DISK_SIZE) -> $MOUNT_POINT"
