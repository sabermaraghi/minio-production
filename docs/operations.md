# Operations Runbook

## Daily Health Check

```bash
# Cluster status
ssh minio-01 'mc admin info myminio'

# All services
for NODE in minio-01 minio-02 minio-03 minio-04; do
  echo -n "$NODE: "
  ssh $NODE 'sudo systemctl is-active minio && curl -sf http://localhost:9000/minio/health/live && echo healthy'
done

# VIP location
ssh ha-minio-01 'ip addr show eth0 | grep "inet "'
ssh ha-minio-02 'ip addr show eth0 | grep "inet "'

# Disk usage
for NODE in minio-01 minio-02 minio-03 minio-04; do
  echo -n "$NODE: "
  ssh $NODE 'df -h /data/minio | tail -1'
done
```

---

## Performance Benchmarking

### Mixed workload (production simulation)

```bash
warp mixed \
  --host 10.10.10.33:9000 \
  --access-key <MINIO_ROOT_USER> \
  --secret-key <MINIO_ROOT_PASSWORD> \
  --bucket warp-test \
  --duration 30s \
  --concurrent 32
```

### Read-only benchmark

```bash
warp get \
  --host 10.10.10.33:9000 \
  --access-key <MINIO_ROOT_USER> \
  --secret-key <MINIO_ROOT_PASSWORD> \
  --bucket warp-test \
  --duration 60s \
  --concurrent 64
```

### Write-only benchmark

```bash
warp put \
  --host 10.10.10.33:9000 \
  --access-key <MINIO_ROOT_USER> \
  --secret-key <MINIO_ROOT_PASSWORD> \
  --bucket warp-test \
  --duration 60s \
  --concurrent 32 \
  --obj.size 10MiB
```

### Raw disk benchmark

```bash
# Read speed
sudo hdparm -t /dev/vdb

# Write speed
sudo fio --name=seqwrite --ioengine=libaio --iodepth=16 \
  --rw=write --bs=1m --direct=1 --size=4g --numjobs=1 \
  --filename=/data/minio/fio-test --group_reporting

# Cleanup
rm -f /data/minio/fio-test
```

### Network bandwidth between nodes

```bash
# On target node (server)
iperf3 -s -D

# From source node (client)
iperf3 -c minio-02 -t 10 -P 4
```

### Expected baseline results

| Metric | Expected | Action if lower |
|--------|----------|-----------------|
| Disk read | ~520 MB/s | Check disk health |
| Disk write | ~520 MB/s | Check disk health |
| Network bandwidth | ~2.5+ Gbits/s | Check network/firewall |
| MinIO GET | ~400+ MB/s | Restart unhealthy nodes |
| MinIO PUT | ~130+ MB/s | Check cluster quorum |

---

## Restarting MinIO

**Single node** (cluster stays up with 3/4 nodes):

```bash
ssh minio-01 'sudo systemctl restart minio'
sleep 10
ssh minio-01 'mc admin info myminio | grep minio-01'
```

**Full cluster restart** (brief downtime):

```bash
# Stop all simultaneously
for NODE in minio-01 minio-02 minio-03 minio-04; do
  ssh $NODE 'sudo systemctl stop minio' &
done
wait

# Start all simultaneously (quorum requires ~simultaneous start)
for NODE in minio-01 minio-02 minio-03 minio-04; do
  ssh $NODE 'sudo systemctl start minio' &
done
wait

sleep 15
ssh minio-01 'mc admin info myminio'
```

---

## HAProxy Failover

### Manual failover to backup

```bash
ssh ha-minio-01 'sudo systemctl stop keepalived'
sleep 5
ssh ha-minio-02 'ip addr show eth0 | grep 10.10.10.30'
```

### Restore master

```bash
ssh ha-minio-01 'sudo systemctl start keepalived'
sleep 15
ssh ha-minio-01 'ip addr show eth0 | grep 10.10.10.30'
```

---

## Troubleshooting

### MinIO fails to start: "local host not found in cluster setup"

```bash
# Check /etc/hosts on the failing node
cat /etc/hosts | grep minio
# Must show:
# 10.10.10.33 minio-01
# 10.10.10.34 minio-02
# 10.10.10.35 minio-03
# 10.10.10.36 minio-04

# Fix if wrong
sudo sed -i 's/<OLD_IP>/<NEW_IP>/g' /etc/hosts
sudo systemctl restart minio
```

### MinIO fails with "InsufficientReadQuorum"

```bash
# Check cluster status
mc admin info myminio
# One or more nodes are offline

# Restart the offline node
ssh minio-0X 'sudo systemctl restart minio'
sleep 15
mc admin info myminio
```

### warp fails with "Resource requested is unwritable"

```bash
# Usually caused by lost cluster quorum
mc admin info myminio

# If all nodes show 4/4 OK, recreate test bucket
mc rb --force myminio/warp-test
mc mb myminio/warp-test

# If nodes show degraded, restart all simultaneously
for NODE in minio-01 minio-02 minio-03 minio-04; do
  ssh $NODE 'sudo systemctl restart minio' &
done
wait
sleep 15
mc admin info myminio
```

### VIP not assigned to either node

```bash
sudo systemctl status keepalived
sudo journalctl -u keepalived -n 30
cat /var/log/keepalived-notify.log

# Check peer connectivity
ping 10.10.10.32   # from master
ping 10.10.10.31   # from backup
```

### High PUT latency or low throughput

```bash
# Check TCP retransmits (high = network congestion)
ss -s | grep retrans

# Verify TCP tuning is applied
sysctl net.ipv4.tcp_rmem

# Check disk I/O wait
iostat -x 1 5

# Check network bandwidth
iperf3 -c minio-02 -t 10 -P 4
```

---

## TCP Tuning (permanent)

Applied to all MinIO nodes in `/etc/sysctl.d/99-minio.conf`:

```bash
# Verify tuning is active
sysctl net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem

# Expected output:
# net.core.rmem_max = 134217728
# net.core.wmem_max = 134217728
# net.ipv4.tcp_rmem = 4096 87380 134217728
```

To reapply after manual change:

```bash
sudo sysctl -p /etc/sysctl.d/99-minio.conf
```

---

## Maintenance Windows

Before stopping any MinIO node:

1. Verify cluster is healthy: `mc admin info myminio`
2. Confirm at least 3/4 nodes will remain online
3. Stop the node: `sudo systemctl stop minio`
4. Perform maintenance
5. Start the node: `sudo systemctl start minio`
6. Verify it rejoined: `mc admin info myminio`

---

## Credentials Reference

| Service | Variable | Location |
|---------|----------|----------|
| MinIO root | `MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD` | `/etc/minio/minio.env` on all nodes |
| MinIO app user | `MINIO_APP_USER` / `MINIO_APP_PASSWORD` | `/root/minio-credentials.txt` on minio-01 |
| HAProxy stats | `HAPROXY_STATS_PASSWORD` | `/etc/haproxy/haproxy.cfg` |

> Store all credentials in a secrets manager (HashiCorp Vault, AWS Secrets Manager) in production.
