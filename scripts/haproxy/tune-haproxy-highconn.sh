#!/usr/bin/env bash
# ==============================================================================
# HAProxy High-Connection Tuning Script
# Tunes OS + HAProxy for 500K concurrent connections (~25M user support)
# Run on BOTH HAProxy nodes: ha-minio-01 and ha-minio-02
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
step()  { echo -e "\n${BLUE}== $* ${NC}"; }

[[ $EUID -ne 0 ]] && err "Run as root: sudo bash $0"

# ==============================================================================
# Target: 500,000 concurrent connections per HAProxy node
# Math:
#   25M total users × 2% peak concurrency = 500K concurrent users
#   ~1 connection per user = 500K connections needed
#   Each connection ~16KB RAM = ~8GB at full load
#   Recommendation: upgrade HAProxy nodes to 16GB RAM for headroom
# ==============================================================================
MAX_CONN=500000
FILE_LIMIT=1000000

step "Configuring file descriptor limits"

cat > /etc/sysctl.d/99-haproxy-tuning.conf << 'SYSCTL'
fs.file-max = 2000000
fs.nr_open  = 2000000

net.ipv4.tcp_max_syn_backlog   = 65536
net.core.somaxconn             = 65536
net.core.netdev_max_backlog    = 65536
net.ipv4.ip_local_port_range   = 1024 65535

net.ipv4.tcp_keepalive_time    = 60
net.ipv4.tcp_keepalive_intvl   = 10
net.ipv4.tcp_keepalive_probes  = 6

net.ipv4.tcp_tw_reuse          = 1
net.ipv4.tcp_fin_timeout       = 15

net.core.rmem_max              = 67108864
net.core.wmem_max              = 67108864
net.ipv4.tcp_rmem              = 4096 87380 67108864
net.ipv4.tcp_wmem              = 4096 65536 67108864

net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc          = fq
SYSCTL

sysctl -p /etc/sysctl.d/99-haproxy-tuning.conf >/dev/null 2>&1
info "Sysctl tuning applied."

cat > /etc/security/limits.d/99-haproxy.conf << LIMITS
haproxy soft nofile ${FILE_LIMIT}
haproxy hard nofile ${FILE_LIMIT}
root    soft nofile ${FILE_LIMIT}
root    hard nofile ${FILE_LIMIT}
LIMITS
info "PAM limits set: nofile=${FILE_LIMIT} for haproxy and root."

step "Patching HAProxy systemd service"
mkdir -p /etc/systemd/system/haproxy.service.d

cat > /etc/systemd/system/haproxy.service.d/limits.conf << OVERRIDE
[Service]
LimitNOFILE=${FILE_LIMIT}
OVERRIDE

systemctl daemon-reload
info "Systemd override written: LimitNOFILE=${FILE_LIMIT}"

step "Deploying updated HAProxy config"
HOSTNAME=$(hostname)
if echo "$HOSTNAME" | grep -qi "01\|master"; then
  CFG_FILE="haproxy-master.cfg"
else
  CFG_FILE="haproxy-backup.cfg"
fi

if [[ -f "$CFG_FILE" ]]; then
  cp /etc/haproxy/haproxy.cfg /etc/haproxy/haproxy.cfg.bak.$(date +%Y%m%d%H%M%S)
  cp "$CFG_FILE" /etc/haproxy/haproxy.cfg
  haproxy -c -f /etc/haproxy/haproxy.cfg && info "HAProxy config validation passed." || err "HAProxy config invalid!"
else
  warn "Config file '$CFG_FILE' not found in current directory."
  warn "Copy haproxy-master.cfg or haproxy-backup.cfg here and re-run."
fi

step "Restarting HAProxy"
systemctl restart haproxy
sleep 2
systemctl is-active haproxy && info "HAProxy restarted successfully." || err "HAProxy failed to start!"

step "Verification"
echo ""
info "File descriptor limit (haproxy process):"
PID=$(pgrep -x haproxy | head -1 || echo "")
if [[ -n "$PID" ]]; then
  cat /proc/${PID}/limits | grep "open files"
fi

echo ""
info "Current sysctl values:"
sysctl fs.file-max net.core.somaxconn net.ipv4.tcp_max_syn_backlog | sed 's/^/    /'

echo ""
info "HAProxy maxconn from config:"
grep "maxconn" /etc/haproxy/haproxy.cfg | grep -v "^#" | sed 's/^/    /'

echo ""
info "Tuning complete on $(hostname) -- $(date)"
echo ""
warn "NOTE: At 500K connections with 8GB RAM, memory will be tight."
warn "      Recommended: upgrade HAProxy nodes to 16GB RAM for comfortable headroom."
warn "      Monitor RAM usage: watch -n1 free -h"
