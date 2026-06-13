#!/usr/bin/env bash
# ==============================================================================
# MinIO Cluster -- Phase 5: HAProxy + Keepalived Setup
# Run this on ha-minio-01 (MASTER)
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
step()  { echo -e "\n${BLUE}== $* ${NC}"; }

[[ $EUID -ne 0 ]] && err "Run as root: sudo bash $0"

# ==============================================================================
# CONFIG
# ==============================================================================
ROLE="MASTER"
PRIORITY=110
PRIVATE_IP="10.10.10.31"
PEER_IP="10.10.10.32"
VIP="10.10.10.30"
INTERFACE="eth0"
VRRP_PASSWORD="<VRRP_PASSWORD>"     # set a strong password, max 8 chars
ROUTER_ID=51
# ==============================================================================

step "Installing HAProxy and Keepalived"
apt-get update -qq
apt-get install -y haproxy keepalived curl
info "Packages installed."

step "Configuring HAProxy"
cp /etc/haproxy/haproxy.cfg /etc/haproxy/haproxy.cfg.bak.$(date +%Y%m%d%H%M%S) 2>/dev/null || true
cp haproxy-master.cfg /etc/haproxy/haproxy.cfg
haproxy -c -f /etc/haproxy/haproxy.cfg && info "HAProxy config validation passed." || err "HAProxy config invalid!"

step "Configuring Keepalived"
cat > /etc/keepalived/keepalived.conf << KEEPALIVED
global_defs {
    router_id haproxy_minio_${ROLE,,}
    vrrp_garp_interval 0.001
    vrrp_gna_interval 0.000001
    script_security on
    enable_script_security
}

vrrp_script chk_haproxy {
    script "/usr/bin/systemctl is-active haproxy"
    interval 2
    weight -30
    fall 2
    rise 2
    user root
}

vrrp_script chk_haproxy_port {
    script "/usr/bin/curl -sf http://127.0.0.1:8404/health"
    interval 3
    weight -20
    fall 2
    rise 2
    user root
}

vrrp_instance VI_MINIO {
    state ${ROLE}
    interface ${INTERFACE}
    virtual_router_id ${ROUTER_ID}
    priority ${PRIORITY}
    advert_int 1
    preempt_delay 10

    authentication {
        auth_type PASS
        auth_pass ${VRRP_PASSWORD}
    }

    unicast_src_ip ${PRIVATE_IP}
    unicast_peer {
        ${PEER_IP}
    }

    virtual_ipaddress {
        ${VIP}/24 dev ${INTERFACE}
    }

    track_script {
        chk_haproxy
        chk_haproxy_port
    }

    notify_master  "/usr/local/bin/vrrp-notify.sh MASTER"
    notify_backup  "/usr/local/bin/vrrp-notify.sh BACKUP"
    notify_fault   "/usr/local/bin/vrrp-notify.sh FAULT"
}
KEEPALIVED

cat > /usr/local/bin/vrrp-notify.sh << 'NOTIFY'
#!/usr/bin/env bash
STATE=$1
LOGFILE="/var/log/keepalived-notify.log"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) -- Keepalived transition to: $STATE" >> "$LOGFILE"
case "$STATE" in
  MASTER)
    systemctl start haproxy 2>/dev/null || true
    ;;
  BACKUP|FAULT)
    ;;
esac
NOTIFY
chmod +x /usr/local/bin/vrrp-notify.sh

step "Configuring UFW firewall"
if command -v ufw &>/dev/null; then
  ufw allow from "${PEER_IP}" proto any comment "Keepalived VRRP peer" 2>/dev/null || true
  ufw allow 80/tcp   comment "HAProxy HTTP" 2>/dev/null || true
  ufw allow 8404/tcp comment "HAProxy Stats" 2>/dev/null || true
  info "UFW rules added."
fi

step "Starting services"
systemctl enable haproxy keepalived
systemctl restart haproxy
sleep 2
systemctl restart keepalived
sleep 3

step "Verification"
systemctl is-active haproxy    && info "HAProxy   : running" || warn "HAProxy   : NOT running"
systemctl is-active keepalived && info "Keepalived: running" || warn "Keepalived: NOT running"

echo ""
if ip addr show "${INTERFACE}" | grep -q "${VIP}"; then
  info "VIP ${VIP} is ASSIGNED to this node (MASTER active)"
else
  warn "VIP ${VIP} is NOT on this node (normal if backup is already master)"
fi

echo ""
info "Checking MinIO backend health..."
for NODE in 10.10.10.33 10.10.10.34 10.10.10.35 10.10.10.36; do
  if curl -sf "http://${NODE}:9000/minio/health/live" &>/dev/null; then
    info "  $NODE:9000 -> healthy"
  else
    warn "  $NODE:9000 -> NOT reachable"
  fi
done

echo ""
info "Phase 5 complete on $(hostname) -- $(date)"
info "  VIP           : ${VIP}"
info "  MinIO API     : http://${VIP}:80"
info "  HAProxy Stats : http://${VIP}:8404/stats"
