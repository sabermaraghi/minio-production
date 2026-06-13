#!/usr/bin/env bash
# ==============================================================================
# MinIO Cluster -- Phase 2: Install & Configure MinIO
# Run on ALL 4 nodes. Run minio-01 FIRST to generate credentials.
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
step()  { echo -e "\n${BLUE}== $* ${NC}"; }

[[ $EUID -ne 0 ]] && err "Run as root: sudo bash $0"

# ==============================================================================
# CLUSTER CONFIG -- must be identical on all nodes
# ==============================================================================
MINIO_RELEASE="RELEASE.2025-03-12T18-04-18Z"
MINIO_DEB_VERSION="20250312180418.0.0"
MC_RELEASE="RELEASE.2025-08-13T08-35-41Z"

DATA_DIR="/data/minio"

NODE1_IP="10.10.10.33";  NODE1_HOST="minio-01"
NODE2_IP="10.10.10.34";  NODE2_HOST="minio-02"
NODE3_IP="10.10.10.35";  NODE3_HOST="minio-03"
NODE4_IP="10.10.10.36";  NODE4_HOST="minio-04"

MINIO_API_PORT="9000"
MINIO_CONSOLE_PORT="9001"
MINIO_ENV_FILE="/etc/minio/minio.env"
MINIO_SITE_NAME="my-minio-cluster"
MINIO_SITE_REGION="ir-teh-1"
# ==============================================================================

# -- Prerequisites -------------------------------------------------------------
step "Verifying prerequisites"
mountpoint -q "$DATA_DIR" || err "$DATA_DIR is not mounted! Run phase1 first."
id minio &>/dev/null      || err "User 'minio' not found! Run phase1 first."
info "Prerequisites OK"

# -- Install MinIO binary (skip if already installed) --------------------------
step "Checking MinIO binary"
if command -v minio &>/dev/null; then
  info "MinIO already installed: $(minio --version | head -1) -- skipping."
else
  ARCH=$(uname -m)
  [[ "$ARCH" == "x86_64" ]]  && ARCH="amd64"
  [[ "$ARCH" == "aarch64" ]] && ARCH="arm64"
  MINIO_URL="https://github.com/minio/minio/releases/download/${MINIO_RELEASE}/minio_${MINIO_DEB_VERSION}_${ARCH}.deb"
  info "Downloading MinIO: $MINIO_URL"
  rm -f /tmp/minio.deb
  curl -fsSL -o /tmp/minio.deb "$MINIO_URL"
  dpkg -i /tmp/minio.deb
  rm -f /tmp/minio.deb
  info "MinIO installed: $(minio --version | head -1)"
fi

# -- Install mc (skip if already installed) ------------------------------------
step "Checking mc client"
if command -v mc &>/dev/null; then
  info "mc already installed: $(mc --version | head -1) -- skipping."
else
  ARCH=$(uname -m)
  [[ "$ARCH" == "x86_64" ]]  && ARCH="amd64"
  [[ "$ARCH" == "aarch64" ]] && ARCH="arm64"
  MC_URL="https://github.com/minio/mc/releases/download/${MC_RELEASE}/mc.linux-${ARCH}.${MC_RELEASE}"
  info "Downloading mc: $MC_URL"
  curl -fsSL -o /tmp/mc "$MC_URL"
  mv /tmp/mc /usr/local/bin/mc
  chmod +x /usr/local/bin/mc
  info "mc installed: $(mc --version | head -1)"
fi

# -- /etc/hosts ----------------------------------------------------------------
step "Configuring /etc/hosts"
for entry in \
  "$NODE1_IP $NODE1_HOST" \
  "$NODE2_IP $NODE2_HOST" \
  "$NODE3_IP $NODE3_HOST" \
  "$NODE4_IP $NODE4_HOST"
do
  HOST=$(echo "$entry" | awk '{print $2}')
  if grep -q "\b${HOST}\b" /etc/hosts 2>/dev/null; then
    sed -i "/\b${HOST}\b/d" /etc/hosts
    warn "$HOST updated in /etc/hosts"
  fi
  echo "$entry" >> /etc/hosts
  info "Added: $entry"
done

# -- System tuning -------------------------------------------------------------
step "Applying system tuning"
cat > /etc/sysctl.d/99-minio.conf << 'SYSCTL'
vm.swappiness = 1
vm.dirty_ratio = 40
vm.dirty_background_ratio = 10
net.core.rmem_max = 134217728
net.core.wmem_max = 134217728
net.ipv4.tcp_rmem = 4096 87380 134217728
net.ipv4.tcp_wmem = 4096 65536 134217728
vm.dirty_ratio = 40
vm.dirty_background_ratio = 10
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.core.netdev_max_backlog = 30000
net.ipv4.tcp_congestion_control = bbr
SYSCTL
sysctl -p /etc/sysctl.d/99-minio.conf >/dev/null 2>&1 || true
info "Sysctl tuning applied."

# -- Environment file ----------------------------------------------------------
step "Creating MinIO environment file"
mkdir -p /etc/minio

if [[ -f "$MINIO_ENV_FILE" ]]; then
  info "Env file already exists at $MINIO_ENV_FILE -- skipping generation."
  info "To regenerate: sudo rm $MINIO_ENV_FILE && sudo bash $0"
else
  ROOT_USER="minioroot"
  ROOT_PASSWORD=$(tr -dc 'A-Za-z0-9!@#%^&*_+=' </dev/urandom | head -c 32)

  cat > "$MINIO_ENV_FILE" << ENV
# MinIO Environment -- production cluster
# Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ) on $(hostname)
# WARNING: This file must be IDENTICAL on all 4 nodes!

MINIO_ROOT_USER=${ROOT_USER}
MINIO_ROOT_PASSWORD=${ROOT_PASSWORD}

MINIO_VOLUMES="http://${NODE1_HOST}:${MINIO_API_PORT}${DATA_DIR} http://${NODE2_HOST}:${MINIO_API_PORT}${DATA_DIR} http://${NODE3_HOST}:${MINIO_API_PORT}${DATA_DIR} http://${NODE4_HOST}:${MINIO_API_PORT}${DATA_DIR}"

MINIO_OPTS="--console-address :${MINIO_CONSOLE_PORT} --address :${MINIO_API_PORT}"

MINIO_SITE_NAME=${MINIO_SITE_NAME}
MINIO_SITE_REGION=${MINIO_SITE_REGION}

MINIO_STORAGE_CLASS_STANDARD=EC:2
MINIO_STORAGE_CLASS_RRS=EC:1

MINIO_API_REQUESTS_MAX=0
MINIO_API_REQUESTS_DEADLINE=10m
MINIO_COMPRESSION_ENABLE=off
MINIO_SCANNER_SPEED=default
ENV

  chmod 600 "$MINIO_ENV_FILE"
  chown minio:minio "$MINIO_ENV_FILE"

  cat > /root/minio-credentials.txt << CREDS
MinIO Cluster Credentials
Generated: $(date -u)
========================================
Root User    : ${ROOT_USER}
Root Password: ${ROOT_PASSWORD}

Cluster nodes (private network):
  minio-01 : http://${NODE1_IP}:${MINIO_API_PORT}
  minio-02 : http://${NODE2_IP}:${MINIO_API_PORT}
  minio-03 : http://${NODE3_IP}:${MINIO_API_PORT}
  minio-04 : http://${NODE4_IP}:${MINIO_API_PORT}

WARNING: Delete this file after storing credentials in a secrets manager!
CREDS
  chmod 600 /root/minio-credentials.txt

  echo ""
  warn "================================================================"
  warn "  CREDENTIALS GENERATED -- SAVE THESE NOW!"
  warn "  Root User    : ${ROOT_USER}"
  warn "  Root Password: ${ROOT_PASSWORD}"
  warn "  Saved to     : /root/minio-credentials.txt"
  warn "================================================================"
  echo ""
  warn "Copy env file to other nodes:"
  warn "  scp $MINIO_ENV_FILE ubuntu@${NODE2_IP}:/tmp/ && ssh ubuntu@${NODE2_IP} 'sudo mkdir -p /etc/minio && sudo mv /tmp/minio.env $MINIO_ENV_FILE && sudo chmod 600 $MINIO_ENV_FILE && sudo chown minio:minio $MINIO_ENV_FILE'"
  warn "  scp $MINIO_ENV_FILE ubuntu@${NODE3_IP}:/tmp/ && ssh ubuntu@${NODE3_IP} 'sudo mkdir -p /etc/minio && sudo mv /tmp/minio.env $MINIO_ENV_FILE && sudo chmod 600 $MINIO_ENV_FILE && sudo chown minio:minio $MINIO_ENV_FILE'"
  warn "  scp $MINIO_ENV_FILE ubuntu@${NODE4_IP}:/tmp/ && ssh ubuntu@${NODE4_IP} 'sudo mkdir -p /etc/minio && sudo mv /tmp/minio.env $MINIO_ENV_FILE && sudo chmod 600 $MINIO_ENV_FILE && sudo chown minio:minio $MINIO_ENV_FILE'"
fi

# -- Systemd service -----------------------------------------------------------
step "Creating systemd service"
cat > /etc/systemd/system/minio.service << 'SERVICE'
[Unit]
Description=MinIO Object Storage
Documentation=https://docs.min.io
Wants=network-online.target
After=network-online.target
AssertFileIsExecutable=/usr/local/bin/minio

[Service]
Type=notify
WorkingDirectory=/usr/local/
User=minio
Group=minio
EnvironmentFile=-/etc/minio/minio.env
ExecStartPre=/bin/bash -c "if [ -z \"${MINIO_VOLUMES}\" ]; then echo \"Variable MINIO_VOLUMES not set\"; exit 1; fi"
ExecStart=/usr/local/bin/minio server $MINIO_OPTS $MINIO_VOLUMES
Restart=always
RestartSec=5s
StartLimitInterval=0
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
NoNewPrivileges=true
LimitNOFILE=65536
TasksMax=infinity
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
SERVICE

systemctl daemon-reload
info "Systemd service created (not started yet)."

# -- Firewall ------------------------------------------------------------------
step "Configuring UFW firewall"
if command -v ufw &>/dev/null; then
  ufw allow from 10.10.10.0/24 to any port 9000 proto tcp comment "MinIO API - cluster internal" 2>/dev/null || true
  ufw allow from 10.10.10.0/24 to any port 9001 proto tcp comment "MinIO Console - cluster internal" 2>/dev/null || true
  info "UFW rules added: 10.10.10.0/24 -> ports 9000, 9001"
else
  warn "UFW not found -- ensure ports 9000 and 9001 are open on the private network."
fi

# -- Summary -------------------------------------------------------------------
step "Phase 2 complete on $(hostname)"
info "MinIO  : $(minio --version | head -1)"
info "mc     : $(mc --version | head -1)"
info "hosts  : configured"
info "sysctl : tuned"
info "systemd: minio.service created (not started)"
echo ""
warn "NEXT: copy /etc/minio/minio.env to other nodes, then run phase2 on them."
