# MinIO Production Cluster
## Distributed Object Storage with HAProxy HA

A production-grade distributed MinIO object storage cluster with HAProxy load balancing,
Keepalived VIP failover, erasure coding, and performance tuning. Designed for social media
applications targeting up to 25 million users.

---

## Architecture Overview

```
                        ┌─────────────────────────────────────┐
                        │           ArvanCloud CDN             │
                        │  s3.example.com / console.example.com│
                        │  Cache hit rate: ~95% of reads       │
                        └──────────────┬──────────────────────┘
                                       │ HTTP :80
                                       ▼
                        ┌─────────────────────────────────────┐
                        │         VIP: 10.10.10.30            │
                        │  (Keepalived VRRP — auto failover)  │
                        └──────────┬──────────────────────────┘
                                   │
               ┌───────────────────┴───────────────────┐
               ▼                                       ▼
  ┌────────────────────────┐             ┌────────────────────────┐
  │  HAProxy MASTER        │             │  HAProxy BACKUP        │
  │  10.10.10.31           │◄──VRRP─────►│  10.10.10.32           │
  │  Priority: 110         │             │  Priority: 90          │
  │  maxconn: 500K         │             │  maxconn: 500K         │
  └────────────┬───────────┘             └────────────────────────┘
               │ leastconn (port 9000) / roundrobin (port 9001)
               │
     ┌─────────┼──────────┬─────────────┐
     ▼         ▼          ▼             ▼
┌─────────┐ ┌─────────┐ ┌─────────┐ ┌─────────┐
│minio-01 │ │minio-02 │ │minio-03 │ │minio-04 │
│10.10.10 │ │10.10.10 │ │10.10.10 │ │10.10.10 │
│  .33    │ │  .34    │ │  .35    │ │  .36    │
│vdb 1TB  │ │vdb 1TB  │ │vdb 1TB  │ │vdb 1TB  │
│XFS      │ │XFS      │ │XFS      │ │XFS      │
└─────────┘ └─────────┘ └─────────┘ └─────────┘
     └─────────────────────────────────────┘
          Erasure Coding EC:2
          4TB raw / ~2TB usable
          virtio block storage (Arvan Cloud)
```

---

## Node Inventory

| Role | Hostname | Private IP | Public IP | RAM | Data Disk |
|------|----------|------------|-----------|-----|-----------|
| MinIO Node 1 | minio-01 | `10.10.10.33` | `203.0.113.10` | 64GB | 1TB XFS |
| MinIO Node 2 | minio-02 | `10.10.10.34` | `203.0.113.11` | 64GB | 1TB XFS |
| MinIO Node 3 | minio-03 | `10.10.10.35` | `203.0.113.12` | 64GB | 1TB XFS |
| MinIO Node 4 | minio-04 | `10.10.10.36` | `203.0.113.13` | 64GB | 1TB XFS |
| HAProxy Master | ha-minio-01 | `10.10.10.31` | `203.0.113.20` | 8GB | — |
| HAProxy Backup | ha-minio-02 | `10.10.10.32` | `203.0.113.21` | 8GB | — |
| **VIP** | — | `10.10.10.30` | — | — | — |

**Private Network:** `10.10.10.0/24` — all inter-node traffic  
**OS:** Ubuntu 24.04 LTS (Noble)  
**APT Mirror:** Sindad (`ir.ubuntu.sindad.cloud`)  
**Disk type:** virtio block device (network-attached, Arvan Cloud shared storage)

---

## Storage

| Property | Value |
|----------|-------|
| Raw capacity | 4TB (4 × 1TB) |
| Usable capacity | ~2TB |
| Erasure coding | EC:2 (2 data + 2 parity shards) |
| Write quorum | 3/4 nodes |
| Read quorum | 2/4 nodes |
| Node failure tolerance | 1 node (write), 2 nodes (read) |

### Storage Planning

| Active users | Storage needed (100MB/user) | Current capacity | Sufficient? |
|-------------|---------------------------|------------------|-------------|
| 20,000 | 2TB | 2TB | Yes (launch) |
| 200,000 | 20TB | 2TB | No — upgrade disks to 10TB |
| 1,000,000 | 100TB | 2TB | No — scale nodes |

**Recommendation for 25M registered / ~1M active users:**
Upgrade each node disk from 1TB → 10TB → 20TB usable total.

---

## Performance Benchmark

### Tools used
- **warp v1.5.0** — MinIO S3 benchmark (mixed workload)
- **fio 3.36** — raw disk I/O benchmark
- **iperf3 3.16** — network bandwidth between nodes
- **hdparm** — disk read speed

### Raw infrastructure measurements

| Component | Metric | Result |
|-----------|--------|--------|
| Disk read (hdparm) | Sequential read | 528 MB/s |
| Disk read (fio, 4 jobs) | Random read | 517 MB/s |
| Disk write (fio) | Sequential write | 520 MB/s |
| Network latency | minio-01 → minio-02 avg | 0.2ms |
| Network bandwidth | 4-stream TCP | ~2.85 Gbits/s |
| Network TCP retransmits | per 10s test | 148,020 ← shared NIC |

### MinIO benchmark results (warp, after TCP tuning)

| Operation | Throughput | p50 Latency | p99 Latency | TTFB median |
|-----------|------------|-------------|-------------|-------------|
| GET | 417 MB/s | 541ms | 3408ms | 62ms |
| PUT | 138 MB/s | 113ms | 329ms | 67ms |
| DELETE | 9.7 obj/s | 3.4ms | 51ms | — |
| STAT | 28 obj/s | 4.4ms | 56ms | — |
| **Total** | **552 MB/s** | — | — | — |

### Bottleneck analysis

```
Disk capacity  : 520 MB/s read & write  ← NOT the bottleneck
Network latency: 0.2ms avg              ← NOT the bottleneck
Network bandwidth: ~2.85 Gbits/s        ← THIS IS the bottleneck

Root cause: shared virtio NIC on Arvan Cloud
  - NIC bursts to 5 Gbits/s for ~1s
  - Then drops to 2-3 Gbits/s due to shared bandwidth contention
  - EC:2 PUT requires writing to 3 nodes simultaneously → 3× network overhead
  - 2.85 Gbits/s ÷ 3 parallel writes ÷ 8 = ~119 MB/s ≈ measured 138 MB/s
```

### Performance improvements applied

| Optimization | Before | After | Improvement |
|-------------|--------|-------|-------------|
| TCP buffer tuning | baseline | applied | PUT p99: 437ms → 329ms (-25%) |
| | | | PUT worst: 45 MB/s → 70 MB/s (+55%) |
| | | | DELETE p99: 161ms → 51ms (-68%) |

### Projected performance with 10 Gbps dedicated NIC

| Metric | Current (shared) | With 10 Gbps dedicated |
|--------|-----------------|------------------------|
| PUT | 138 MB/s | ~400-500 MB/s (3-4×) |
| GET | 417 MB/s | ~520 MB/s (disk-limited) |
| Total | 552 MB/s | ~1000+ MB/s |
| PUT p99 | 329ms | ~80-100ms |

---

## Capacity Planning

### With current infrastructure + CDN (95% cache hit rate)

```
PUT throughput: 138 MB/s
Average upload: 2MB photo

Uploads/second: 69
If 5% of active users are uploading simultaneously:
  Concurrent active users: 69 ÷ 0.05 = 1,380
  Total registered users (2% peak): 1,380 ÷ 0.02 = ~70,000

With CDN absorbing 95% of reads:
  Effective GET capacity: 417 MB/s → handles ~8,300 MB/s CDN origin traffic
  GET requests/s: 4,150 view/s
  Total actions/s: 4,220
  Concurrent active: 4,220 × 30s = 126,000
  Total registered (2% peak): ~6,300,000
```

| Scenario | Concurrent Users | Total Users |
|----------|-----------------|-------------|
| No CDN | ~1,400 | ~70,000 |
| With CDN (95% cache) | ~126,000 | **~6.3M** |
| With CDN + 10 Gbps NIC | ~500,000 | **~25M** |

---

## Application Buckets

| Bucket | Versioning | Object Lock | Lifecycle |
|--------|------------|-------------|-----------|
| `app-media` | Yes | No | — |
| `app-static` | No | No | — |
| `app-backups` | Yes | No | — |
| `app-nft-assets` | Yes | Yes (GOVERNANCE 365d) | — |
| `app-logs` | No | No | Expire after 90 days |

---

## Deployment Scripts

| Script | Purpose | Run on |
|--------|---------|--------|
| `scripts/utils/setup-ubuntu24.sh` | Sindad mirror + DNS | All nodes |
| `scripts/minio/phase1-disk-prepare.sh` | Format `/dev/vdb` as XFS | All MinIO nodes |
| `scripts/minio/phase2-install-minio.sh` | Install MinIO + mc | All MinIO nodes |
| `scripts/minio/phase3-start-cluster.sh` | Start distributed cluster | All MinIO nodes simultaneously |
| `scripts/minio/phase4-verify-init.sh` | Verify + create buckets | minio-01 only |
| `scripts/haproxy/phase5-haproxy-master.sh` | HAProxy + Keepalived MASTER | ha-minio-01 |
| `scripts/haproxy/phase5-haproxy-backup.sh` | HAProxy + Keepalived BACKUP | ha-minio-02 |
| `scripts/haproxy/tune-haproxy-highconn.sh` | Tune for 500K connections | Both HAProxy nodes |

---

## Quick Commands

```bash
# Cluster health
mc admin info myminio

# All node status
for NODE in minio-01 minio-02 minio-03 minio-04; do
  echo -n "$NODE: "
  ssh $NODE 'sudo systemctl is-active minio && curl -sf http://localhost:9000/minio/health/live && echo healthy'
done

# VIP location
ssh ha-minio-01 'ip addr show eth0 | grep "inet "'
ssh ha-minio-02 'ip addr show eth0 | grep "inet "'

# Performance benchmark
warp mixed \
  --host 10.10.10.33:9000 \
  --access-key <MINIO_ROOT_USER> \
  --secret-key <MINIO_ROOT_PASSWORD> \
  --bucket warp-test \
  --duration 30s \
  --concurrent 32

# Raw disk benchmark
sudo fio --name=seqwrite --ioengine=libaio --iodepth=16 \
  --rw=write --bs=1m --direct=1 --size=4g --numjobs=1 \
  --filename=/data/minio/fio-test --group_reporting

# Network bandwidth between nodes
iperf3 -c minio-02 -t 10 -P 4
```

---

## Repository Structure

```
.
├── README.md
├── docs/
│   ├── architecture.md
│   ├── deployment-guide.md
│   └── operations.md
├── scripts/
│   ├── minio/
│   │   ├── phase1-disk-prepare.sh
│   │   ├── phase2-install-minio.sh
│   │   ├── phase3-start-cluster.sh
│   │   └── phase4-verify-init.sh
│   ├── haproxy/
│   │   ├── haproxy-master.cfg
│   │   ├── haproxy-backup.cfg
│   │   ├── phase5-haproxy-master.sh
│   │   ├── phase5-haproxy-backup.sh
│   │   └── tune-haproxy-highconn.sh
│   └── utils/
│       └── setup-ubuntu24.sh
└── interview/
    └── interview-qa.md
```
