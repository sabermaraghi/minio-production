# MinIO Cluster — Interview Q&A

---

## Architecture

**Q: What is the architecture of this MinIO cluster?**

Two layers:

- **Storage layer:** 4 MinIO nodes in distributed Active-Active mode. All nodes participate equally in reads and writes — no primary/secondary. HAProxy distributes across all 4 using `leastconn`.
- **Load balancing layer:** 2 HAProxy nodes in Active-Passive mode, sharing a VIP via Keepalived/VRRP. Only the VIP holder serves traffic. Failover is automatic in ~2-3 seconds.

**Q: Active-Active or Active-Passive?**

Both, at different layers:
- **HAProxy: Active-Passive** — one node holds the VIP, the other is on standby.
- **MinIO: Active-Active** — all 4 storage nodes serve reads and writes simultaneously.

---

## Performance

**Q: What performance did you measure and with what tools?**

Three benchmark tools were used:

**warp v1.5.0** (MinIO S3 benchmark):
| Operation | Throughput | p50 | p99 | TTFB |
|-----------|------------|-----|-----|------|
| GET | 417 MB/s | 541ms | 3408ms | 62ms |
| PUT | 138 MB/s | 113ms | 329ms | 67ms |
| Total | 552 MB/s | — | — | — |

**fio 3.36** (raw disk):
- Sequential read: 517 MB/s
- Sequential write: 520 MB/s

**iperf3** (network):
- Bandwidth: ~2.85 Gbits/s sustained
- Latency: 0.2ms average between nodes
- TCP retransmits: 148,020 / 10s (high — shared NIC)

**Q: What do Throughput, p50, p99, TTFB mean?**

**Throughput:** Data moved per second. 417 MB/s GET means 417 users can simultaneously download a 1MB photo.

**p50:** 50% of requests complete faster than this. PUT p50 of 113ms means half of uploads acknowledge in ~0.1 second.

**p99:** The worst 1% experience. PUT p99 of 329ms is acceptable. GET p99 of 3408ms is elevated under high concurrency — mitigated by CDN caching 95%+ of reads.

**TTFB (Time To First Byte):** Time until data starts arriving. GET TTFB of 62ms median means streaming starts quickly.

**Q: What was the bottleneck and how did you find it?**

Found through systematic benchmarking:

1. `hdparm` and `fio` showed disk at ~520 MB/s — faster than MinIO's measured throughput. **Disk is not the bottleneck.**
2. `ping` showed 0.2ms latency — excellent. **Latency is not the bottleneck.**
3. `iperf3` showed 148,020 TCP retransmits and bandwidth dropping from 5 Gbits/s burst to ~2.85 Gbits/s sustained. **Shared NIC bandwidth is the bottleneck.**

Root cause:
```
EC:2 PUT → writes to 3 nodes simultaneously
2.85 Gbits/s ÷ 3 parallel writes ÷ 8 = ~119 MB/s ≈ measured 138 MB/s ✓
```

**Q: What optimizations did you apply?**

**TCP buffer tuning** (permanent, in `/etc/sysctl.d/99-minio.conf`):
```bash
net.core.rmem_max = 134217728    # 128MB receive buffer
net.core.wmem_max = 134217728    # 128MB send buffer
net.ipv4.tcp_rmem = 4096 87380 134217728
net.ipv4.tcp_wmem = 4096 65536 134217728
```

Results: PUT p99 -25% (437→329ms), PUT worst-case +55% (45→70 MB/s), DELETE p99 -68% (161→51ms).

**HAProxy tuning** (permanent):
- `maxconn` 100K → 500K
- `LimitNOFILE` 65,536 → 1,000,000
- TCP congestion control: BBR
- TCP somaxconn: 65,536

**Q: Can this support 25 million users?**

With CDN caching 95%+ of reads:

| Infrastructure | Total Users |
|---------------|-------------|
| Current (shared NIC, no CDN) | ~70,000 |
| Current + CDN 95% cache | **~6.3M** |
| 10 Gbps dedicated NIC + CDN | **~25M** |

For 25M users, the key requirement is **10 Gbps dedicated bandwidth** from Arvan Cloud. The NIC hardware is already 10 Gbps but bandwidth is shared between tenants — dedicated bandwidth would push PUT to ~400-500 MB/s (3-4× improvement).

**Q: How does 552 MB/s support 6 million users?**

Concurrent connections ≠ total users.

```
PUT: 138 MB/s → 69 uploads/s (2MB photos)
If 5% of active users upload simultaneously:
  Active users = 69 ÷ 0.05 = 1,380 concurrent
  Total registered (2% peak concurrency) = 1,380 ÷ 0.02 = 69,000

With CDN absorbing 95% of reads:
  MinIO handles only writes + 5% of reads
  Effective read capacity: 417 MB/s → ~8,300 MB/s CDN origin
  Total actions/s: ~4,220
  Concurrent active users: 4,220 × 30s = 126,000
  Total registered: ~6,300,000
```

---

## Storage

**Q: What is Erasure Coding and why EC:2?**

Erasure coding splits objects into data and parity shards across nodes. Unlike replication, it doesn't store full copies — it stores mathematical redundancy to reconstruct data if shards are lost.

With 4 nodes and EC:2:
- 2 data shards + 2 parity shards
- Survives 1 node failure for writes, 2 for reads
- ~50% storage efficiency vs ~33% for 3× replication

EC:2 is optimal for a 4-node cluster balancing durability and storage efficiency.

**Q: What disk type are you using and does it affect performance?**

All nodes use **virtio block devices** — network-attached storage provided by Arvan Cloud. The `vdb` prefix confirms this (virtio = virtual I/O).

Raw disk speed is ~520 MB/s (confirmed with hdparm and fio), which is not the bottleneck. However, virtio disks share backend storage infrastructure with other tenants, which can cause occasional I/O spikes — visible in PUT worst-case variance (70 MB/s vs 138 MB/s average).

**Q: How much storage for 25M users?**

Assuming 10% of users upload 100MB video:
```
2,500,000 × 100MB = 250TB needed
Current cluster: 2TB → sufficient for ~20,000 users

Upgrade path:
  1TB → 10TB disks: 20TB usable → ~200,000 active users
  Add nodes to 8: 40TB usable → ~400,000 active users
  Tiered storage (hot on MinIO, cold on cheaper storage): scales further
```

---

## High Availability

**Q: How does Keepalived VRRP work?**

Both HAProxy nodes advertise for the VIP. The higher-priority node (110 vs 90) wins and assigns the VIP to its interface. Every second, the master sends a heartbeat. After 2 missed heartbeats (~2s), the backup promotes itself.

Unicast mode is used because Arvan Cloud blocks multicast between VMs.

**Q: What is the failover time?**

- HAProxy layer: ~2-3 seconds (VRRP detection + VIP reassignment) — **tested and verified**
- MinIO layer: ~15 seconds (3 failed health checks × 5s before HAProxy removes the node)

**Q: Is there a single point of failure?**

- HAProxy: No — Active-Passive with tested automatic failover
- MinIO: No — Active-Active, tolerates 1 node failure for full operation
- Network: The private network is managed by Arvan Cloud — potential cloud provider SPOF
- Storage: virtio disks share Arvan backend — partial SPOF mitigated by EC:2

---

## Networking

**Q: Why use a VIP instead of DNS round-robin?**

DNS has TTL-based propagation (minutes vs seconds), no health awareness, and clients cache stale records. VIP + VRRP provides sub-5-second failover with no client changes needed.

**Q: Why HAProxy instead of Nginx?**

HAProxy is purpose-built for load balancing:
- `leastconn` algorithm ideal for variable S3 payload sizes
- Native TCP/HTTP health checks with rise/fall thresholds
- Real-time stats API at `/stats`
- Better long-lived connection handling for S3 streaming
- Lower overhead for pure proxy workloads

Nginx excels as a web server/reverse proxy. For pure load balancing at scale, HAProxy is the industry standard.

**Q: Why does the shared NIC cause so many TCP retransmits?**

When multiple tenants share a physical NIC on the same host:
1. Burst bandwidth is available when the link is underutilized (~5 Gbits/s first second)
2. As traffic increases, the shared buffer fills
3. TCP congestion control kicks in, reducing window size
4. Packets are dropped and retransmitted

With 148,020 retransmits in 10 seconds across 4 streams, the NIC is clearly saturated during high concurrency. TCP buffer tuning reduces this by giving TCP more headroom before it starts throttling.
