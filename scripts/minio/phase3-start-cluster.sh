#!/usr/bin/env bash
# ==============================================================================
# MinIO Cluster -- Phase 3: Start Cluster
#
# WARNING: Run this on ALL 4 nodes within ~30 seconds of each other.
# MinIO distributed mode requires a quorum -- nodes wait for each other.
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
step()  { echo -e "\n${BLUE}== $* ${NC}"; }

[[ $EUID -ne 0 ]] && err "Run as root: sudo bash $0"

# -- Cluster node private IPs --------------------------------------------------
ALL_NODES=("10.10.10.33" "10.10.10.34" "10.10.10.35" "10.10.10.36")
MINIO_PORT="9000"

# -- Pre-flight checks ---------------------------------------------------------
step "Pre-flight checks"

[[ -f /etc/minio/minio.env ]]   || err "/etc/minio/minio.env not found! Run phase2 first."
mountpoint -q /data/minio       || err "/data/minio not mounted! Run phase1 first."

set +u
source /etc/minio/minio.env 2>/dev/null || true
set -u
[[ -z "${MINIO_ROOT_USER:-}"     ]] && err "MINIO_ROOT_USER not set in env file!"
[[ -z "${MINIO_ROOT_PASSWORD:-}" ]] && err "MINIO_ROOT_PASSWORD not set in env file!"
[[ -z "${MINIO_VOLUMES:-}"       ]] && err "MINIO_VOLUMES not set in env file!"
info "Environment file OK"

sudo -u minio test -w /data/minio || err "/data/minio not writable by minio user!"
info "Data directory writable"

# -- Connectivity check --------------------------------------------------------
step "Checking connectivity to all cluster nodes"
CURRENT_IP=$(ip addr show eth0 | grep 'inet ' | awk '{print $2}' | cut -d/ -f1)

for NODE_IP in "${ALL_NODES[@]}"; do
  if [[ "$NODE_IP" == "$CURRENT_IP" ]]; then
    info "  $NODE_IP -> self (OK)"
    continue
  fi
  if ping -c 1 -W 2 "$NODE_IP" &>/dev/null; then
    info "  $NODE_IP -> reachable"
  else
    err "  $NODE_IP -> NOT reachable! Check private network / firewall."
  fi
done

# -- Enable and start MinIO ----------------------------------------------------
step "Starting MinIO service"
systemctl enable minio
systemctl start minio

info "Service started. Waiting for MinIO to initialize (up to 90s)..."
info "Note: if other nodes are not yet started, MinIO will wait for quorum."

TIMEOUT=90
COUNT=0
while [[ $COUNT -lt $TIMEOUT ]]; do
  if curl -sf "http://localhost:${MINIO_PORT}/minio/health/live" &>/dev/null; then
    echo ""
    info "MinIO is healthy!"
    break
  fi
  sleep 2
  COUNT=$((COUNT + 2))
  echo -n "."
done
echo ""

if [[ $COUNT -ge $TIMEOUT ]]; then
  warn "MinIO did not respond within ${TIMEOUT}s."
  warn "This is expected if the other nodes have not started yet."
  warn "Start phase3 on the remaining nodes, then check:"
  warn "  journalctl -u minio -f"
else
  step "Service Status"
  systemctl status minio --no-pager -l
fi

echo ""
info "Phase 3 complete on $(hostname) -- $(date)"
info "  Monitor : journalctl -u minio -f"
info "  Health  : curl http://localhost:9000/minio/health/live"
