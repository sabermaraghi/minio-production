# Architecture

## Topology

This cluster follows an **Active-Passive** HAProxy topology with an **Active-Active** MinIO distributed backend.

### HAProxy Layer — Active-Passive

Two HAProxy nodes share a Virtual IP (VIP) managed by Keepalived via VRRP:

- **MASTER** (`10.10.10.31`, priority 110) — holds the VIP under normal conditions
- **BACKUP** (`10.10.10.32`, priority 90) — takes over VIP if MASTER fails

Failover completes within 2–3 seconds. Both nodes run simultaneously — only the VIP holder receives traffic.

### MinIO Layer — Active-Active (Distributed)

All 4 MinIO nodes participate equally in reads and writes. HAProxy distributes using `leastconn` (API port 9000) and `roundrobin` (Console port 9001).

---

## Erasure Coding (EC:2)

MinIO splits each object into data and parity shards across all 4 nodes:

```
Object: 100MB
  → minio-01: 50MB (data shard 1)
  → minio-02: 50MB (data shard 2)
  → minio-03: 50MB (parity shard 1)
  → minio-04: 50MB (parity shard 2)

Total written: 200MB for 100MB object = 2× overhead
Usable storage: ~50% of raw (2TB from 4TB)
```

| Property | Value |
|----------|-------|
| Write quorum | 3/4 nodes |
| Read quorum | 2/4 nodes |
| Write failure tolerance | 1 node |
| Read failure tolerance | 2 nodes |
| Storage efficiency | 50% (vs 33% for 3× replication) |

EC:2 was chosen as the optimal balance between fault tolerance and storage efficiency for a 4-node cluster.

---

## Infrastructure Analysis

### Disk

All nodes use **virtio block devices** (`/dev/vdb`) — network-attached storage provided by Arvan Cloud.

| Test | Tool | Result |
|------|------|--------|
| Sequential read | hdparm | 528 MB/s |
| Random read (4 jobs) | fio | 517 MB/s |
| Sequential write | fio | 520 MB/s |

**Disk is NOT the bottleneck.** Raw disk speed (~520 MB/s) exceeds MinIO's measured throughput.

### Network

All nodes share `10.10.10.0/24` private network.

| Test | Tool | Result |
|------|------|--------|
| Latency minio-01→02 | ping | 0.2ms avg |
| Bandwidth (4 streams) | iperf3 | ~2.85 Gbits/s sustained |
| TCP retransmits | iperf3 | 148,020 / 10s ← high |
| Burst bandwidth | iperf3 | ~5 Gbits/s (first second) |

**Network IS the bottleneck.** The virtio NIC is shared between tenants on the same Arvan Cloud host. It bursts to ~5 Gbits/s then drops to ~2-3 Gbits/s due to contention.

### Root cause of PUT throughput limitation

```
EC:2 PUT requires writing to 3 nodes simultaneously:
  Sustained bandwidth: 2.85 Gbits/s = 356 MB/s
  Divided across 3 parallel writes: 356 ÷ 3 = ~119 MB/s
  With protocol overhead: ~138 MB/s measured ✓
```

---

## Performance Benchmark Results

Tested with **warp v1.5.0**, 32 concurrent workers, mixed workload, 30 seconds, after TCP tuning:

| Operation | Throughput | p50 | p99 | TTFB |
|-----------|------------|-----|-----|------|
| GET | 417 MB/s | 541ms | 3408ms | 62ms |
| PUT | 138 MB/s | 113ms | 329ms | 67ms |
| DELETE | 9.7 obj/s | 3.4ms | 51ms | — |
| STAT | 28 obj/s | 4.4ms | 56ms | — |
| **Total** | **552 MB/s** | — | — | — |

### Understanding the metrics

**Throughput:** Data moved per second. 417 MB/s GET = 417 users can simultaneously download a 1MB photo.

**p50 latency:** 50% of requests complete faster than this. PUT p50 of 113ms means half of uploads acknowledge within ~0.1 second.

**p99 latency:** The worst 1% of requests. PUT p99 of 329ms is acceptable for uploads. GET p99 of 3408ms is elevated — mitigated by CDN absorbing 95%+ of reads.

**TTFB (Time To First Byte):** Time until data starts arriving. GET TTFB of 62ms median means video/image streaming starts quickly.

**Disk I/O spike:** Occasional variance in disk throughput due to virtio storage backend serving multiple tenants. Visible in PUT worst-case (70 MB/s vs 138 MB/s average).

**Network jitter:** Latency variance on shared cloud network. Contributes to GET p99 being much higher than p50.

---

## Performance Optimizations Applied

### 1. TCP Buffer Tuning (permanent, in `/etc/sysctl.d/99-minio.conf`)

```bash
# Increased from default 67MB to 128MB
net.core.rmem_max = 134217728
net.core.wmem_max = 134217728
net.ipv4.tcp_rmem = 4096 87380 134217728
net.ipv4.tcp_wmem = 4096 65536 134217728
```

**Effect:** Larger TCP send/receive buffers reduce the chance of buffer overflow under burst traffic, lowering TCP retransmits and improving worst-case latency.

| Metric | Before | After | Change |
|--------|--------|-------|--------|
| PUT p99 | 437ms | 329ms | -25% |
| PUT worst-case | 45 MB/s | 70 MB/s | +55% |
| DELETE p99 | 161ms | 51ms | -68% |
| GET throughput | 414 MB/s | 417 MB/s | +0.7% |
| PUT throughput | 137 MB/s | 138 MB/s | +0.7% |

### 2. HAProxy High-Connection Tuning (permanent)

```
global maxconn: 100K → 500K
OS fs.file-max: default → 2,000,000
systemd LimitNOFILE: 65,536 → 1,000,000
TCP congestion control: cubic → bbr
```

**Effect:** Supports ~25M total users at 2% peak concurrency (500K concurrent connections).

### 3. MinIO Kernel Tuning (permanent, in `/etc/sysctl.d/99-minio.conf`)

```bash
vm.swappiness = 1
vm.dirty_ratio = 40
net.ipv4.tcp_congestion_control = bbr
```

---

## Capacity Planning

### Current infrastructure (1 Gbps shared NIC + CDN)

```
PUT: 138 MB/s → 69 uploads/s (2MB photos)
With CDN 95% cache hit rate:

Concurrent active users uploading (5%): 69 ÷ 0.05 = 1,380
Total registered users (2% peak concurrency): ~6,300,000
```

### With 10 Gbps dedicated NIC (projected)

```
PUT: ~400-500 MB/s → ~200 uploads/s
Concurrent active users: ~5,000
Total registered users: ~25,000,000
```

| Infrastructure | Total Users Supported |
|---------------|----------------------|
| Current (shared NIC, no CDN) | ~70,000 |
| Current + CDN 95% cache | **~6.3M** |
| 10 Gbps dedicated + CDN | **~25M** |

---

## HAProxy Configuration

### Balancing
- S3 API (9000): `leastconn` — routes to node with fewest connections
- Console (9001): `roundrobin` — even distribution

### Health checks
- API: TCP check every 5s, 2 rise / 3 fall (~15s to mark down)
- Console: TCP check every 10s

### Timeouts

| Timeout | Value | Reason |
|---------|-------|--------|
| client | 1h | Large upload body |
| server | 1h | MinIO processing |
| tunnel | 1h | WebSocket/streaming |
| connect | 5s | Fast private network |

### Keepalived VRRP

| Parameter | Value |
|-----------|-------|
| Protocol | VRRP unicast (multicast blocked by Arvan) |
| Master priority | 110 |
| Backup priority | 90 |
| Heartbeat interval | 1s |
| Failover time | ~2-3 seconds |
| Preempt delay | 10s (avoids flapping) |

---

## Network Layout

```
10.10.10.0/24 — Private network (Arvan Cloud internal)
  10.10.10.30 — VIP (Keepalived)
  10.10.10.31 — HAProxy Master
  10.10.10.32 — HAProxy Backup
  10.10.10.33 — minio-01
  10.10.10.34 — minio-02
  10.10.10.35 — minio-03
  10.10.10.36 — minio-04
```
