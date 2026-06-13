#!/usr/bin/env bash
# ==============================================================================
# Ubuntu 24.04 Noble -- Sindad Mirror & DNS Setup
# Replaces default apt sources with Sindad mirror (Iran-accessible)
# Sets DNS servers to Sindad DNS
# Run on ALL nodes before any apt operations
# ==============================================================================
set -euo pipefail

NETPLAN_FILE=$(ls /etc/netplan/*.yaml 2>/dev/null | head -n1)
[[ -z "$NETPLAN_FILE" ]] && { echo "[ERROR] No netplan file found!"; exit 1; }

# -- 1. Backup -----------------------------------------------------------------
echo "==> [1/4] Backing up $NETPLAN_FILE ..."
sudo cp "$NETPLAN_FILE" "${NETPLAN_FILE}.bak"
echo "    Backup saved: ${NETPLAN_FILE}.bak"

# -- 2. Force DNS on ALL interfaces --------------------------------------------
echo "==> [2/4] Forcing DNS 37.32.2.2 / 37.32.2.4 on all interfaces..."

python3 -c "import yaml" 2>/dev/null || sudo apt-get install -y python3-yaml

sudo python3 << 'PYEOF'
import yaml, glob

filepath = glob.glob('/etc/netplan/*.yaml')[0]

with open(filepath) as f:
    cfg = yaml.safe_load(f)

dns = {'addresses': ['37.32.2.2', '37.32.2.4']}

for section in ['ethernets', 'wifis', 'bonds', 'bridges', 'vlans']:
    for name, iface in cfg.get('network', {}).get(section, {}).items():
        iface['nameservers'] = dns
        print(f"    [OK] {name}")

with open(filepath, 'w') as f:
    yaml.dump(cfg, f, default_flow_style=False, allow_unicode=True)
PYEOF

# -- 3. Replace apt sources with Sindad mirror for Ubuntu 24 Noble -------------
echo "==> [3/4] Replacing apt sources with Sindad mirror..."
sudo rm -f /etc/apt/sources.list \
           /etc/apt/sources.list.d/*.list \
           /etc/apt/sources.list.d/ubuntu.sources

sudo tee /etc/apt/sources.list.d/sindad.list > /dev/null << 'EOF'
deb https://ir.ubuntu.sindad.cloud/ubuntu/ noble           main restricted universe multiverse
deb https://ir.ubuntu.sindad.cloud/ubuntu/ noble-updates   main restricted universe multiverse
deb https://ir.ubuntu.sindad.cloud/ubuntu/ noble-backports main restricted universe multiverse
deb https://ir.ubuntu.sindad.cloud/ubuntu/ noble-security  main restricted universe multiverse
EOF
echo "    [OK] /etc/apt/sources.list.d/sindad.list written"

# -- 4. Apply netplan + apt update ---------------------------------------------
echo "==> [4/4] Applying netplan..."
sudo netplan apply
sleep 2

echo "==> Running apt update..."
sudo apt update

echo ""
echo "==> All done [OK]"
