#!/usr/bin/env bash
# ==============================================================================
# MinIO Cluster -- Phase 4: Verify & Initialize
# Run from ONE node only (minio-01 recommended)
# ==============================================================================
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
step()  { echo -e "\n${BLUE}== $* ${NC}"; }

[[ $EUID -ne 0 ]] && err "Run as root: sudo bash $0"

# -- Load credentials ----------------------------------------------------------
[[ -f /etc/minio/minio.env ]] || err "/etc/minio/minio.env not found!"
set +u
source /etc/minio/minio.env
set -u

CLUSTER_URL="http://10.10.10.33:9000"
MC_ALIAS="myminio"
ALL_NODES=("10.10.10.33" "10.10.10.34" "10.10.10.35" "10.10.10.36")

# -- Wait for all nodes to be healthy ------------------------------------------
step "Waiting for all cluster nodes to be ready"
for NODE in "${ALL_NODES[@]}"; do
  echo -n "  Waiting for $NODE:9000 ..."
  COUNT=0
  while ! curl -sf "http://${NODE}:9000/minio/health/live" &>/dev/null; do
    sleep 2; COUNT=$((COUNT + 2))
    echo -n "."
    if [[ $COUNT -ge 120 ]]; then
      echo ""
      err "$NODE not ready after 120s! Check: ssh ubuntu@$NODE 'sudo journalctl -u minio -n 30'"
    fi
  done
  echo " OK"
done
info "All 4 nodes are healthy!"

# -- Configure mc alias --------------------------------------------------------
step "Configuring mc client alias"
mc alias set "$MC_ALIAS" "$CLUSTER_URL" "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" --api S3v4
info "mc alias '$MC_ALIAS' set to $CLUSTER_URL"

# -- Cluster info --------------------------------------------------------------
step "Cluster Information"
mc admin info "$MC_ALIAS"

# -- Create buckets ------------------------------------------------------------
step "Creating application buckets"

create_bucket() {
  local BUCKET="$1"
  local VERSIONING="${2:-false}"
  local LOCK="${3:-false}"

  if mc ls "${MC_ALIAS}/${BUCKET}" &>/dev/null 2>&1; then
    warn "Bucket '$BUCKET' already exists, skipping."
    return
  fi

  if [[ "$LOCK" == "true" ]]; then
    mc mb --with-lock "${MC_ALIAS}/${BUCKET}"
    mc retention set --default GOVERNANCE 365d "${MC_ALIAS}/${BUCKET}"
    info "Created bucket: $BUCKET (object lock: GOVERNANCE 365d)"
  else
    mc mb "${MC_ALIAS}/${BUCKET}"
    info "Created bucket: $BUCKET"
  fi

  if [[ "$VERSIONING" == "true" ]]; then
    mc version enable "${MC_ALIAS}/${BUCKET}"
    info "  Versioning enabled on: $BUCKET"
  fi
}

create_bucket "app-media"      "true"  "false"
create_bucket "app-static"     "false" "false"
create_bucket "app-backups"    "true"  "false"
create_bucket "app-nft-assets" "true"  "true"
create_bucket "app-logs"       "false" "false"

# -- Lifecycle policies --------------------------------------------------------
step "Setting lifecycle policies"
mc ilm rule add \
  --expiry-days 90 \
  "${MC_ALIAS}/app-logs" && info "Lifecycle set on app-logs: expire after 90 days"

# -- Create application service account ----------------------------------------
step "Creating application service account"

cat > /tmp/app-policy.json << 'POLICY'
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetObject",
        "s3:PutObject",
        "s3:DeleteObject",
        "s3:ListBucket",
        "s3:GetBucketLocation"
      ],
      "Resource": [
        "arn:aws:s3:::app-*",
        "arn:aws:s3:::app-*/*"
      ]
    }
  ]
}
POLICY

mc admin policy create "$MC_ALIAS" app-policy /tmp/app-policy.json 2>/dev/null || \
  warn "Policy 'app-policy' already exists."

APP_USER="app-service"
APP_PASS=$(tr -dc 'A-Za-z0-9!@#%^&*_+=' </dev/urandom | head -c 24)

if mc admin user info "$MC_ALIAS" "$APP_USER" &>/dev/null 2>&1; then
  warn "User '$APP_USER' already exists."
else
  mc admin user add "$MC_ALIAS" "$APP_USER" "$APP_PASS"
  mc admin policy attach "$MC_ALIAS" app-policy --user "$APP_USER"
  info "App user created: $APP_USER"

  cat >> /root/minio-credentials.txt << APPUSER

Application Service Account
========================================
User    : ${APP_USER}
Password: ${APP_PASS}
Policy  : app-policy (read/write on app-* buckets only)
APPUSER

  echo ""
  warn "================================================================"
  warn "  APP CREDENTIALS -- SAVE THESE!"
  warn "  User: ${APP_USER}"
  warn "  Pass: ${APP_PASS}"
  warn "================================================================"
fi

rm -f /tmp/app-policy.json

# -- Final verification --------------------------------------------------------
step "Final Verification"
echo ""
info "Buckets:"
mc ls "$MC_ALIAS"
echo ""
info "Users:"
mc admin user list "$MC_ALIAS"
echo ""
info "Cluster health:"
mc admin info "$MC_ALIAS" | grep -E "Status|Uptime|Version|Drives" || true

echo ""
info "Phase 4 complete -- cluster is ready!"
echo ""
info "  Console (private): http://10.10.10.33:9001"
info "  API (private)    : http://10.10.10.33:9000"
info "  Credentials file : /root/minio-credentials.txt"
echo ""
warn "Next step: Set up HAProxy for external load balancing (phase5)"
