# Export server sizing report

Load test of `public.ecr.aws/zuin/highcharts-export-server:2.2.0` (export server 6.0.0, Debian chromium 159) on EKS, 2026-12-18. Tooling and raw results: [README.md](README.md), [`results/`](results/).

## Recommendation

| Setting | Recommended | Production today | Why |
|---|---|---|---|
| `POOL_MIN_WORKERS` / `POOL_MAX_WORKERS` | `1` / `1` | `1` / `1` | With 2 or 4 workers, exports hang until the 60 s timeout. 1 worker had no failures in 10,809 exports. |
| CPU request / limit | `1` / `1` | `500m` / `4` | One worker cannot use more than ~1.6 cores. At 1 vCPU every core is busy, so the request should equal what the pod uses. |
| Memory request / limit | `1Gi` / `1536Mi` | `2Gi` / `2Gi` | Peak 769 MiB, flat over a 30 min soak. The limit leaves room for charts larger than the test's heavy chart. |
| Architecture | amd64 (c6a/m6a) | amd64 | 33% more exports per vCPU than Graviton, and 15% cheaper per export. arm64 works too if Graviton capacity is cheaper for you. |
| Replicas | `max(2, ceil(peak req/s ÷ per-pod capacity × 1.4))` | 1 | One replica has no redundancy, and throughput scales only by adding pods. |
| HPA | CPU, 70% of request, `minReplicas: 2` | none | CPU reaches 100% as soon as one export waits, so CPU tracks load well. |
| Probes | see [Probes](#probes) | readiness and liveness after 20 s | Ready 2–7 s after the container starts; `/health` stayed responsive at full load. |
| Queueing | `POOL_QUEUE_LIMIT=30`, `POOL_ACQUIRE_TIMEOUT=10000`, `EXPORT_RASTERIZATION_TIMEOUT=15000` | `100`, `60000`, `60000` | Derived, not measured: fail fast so callers retry and the HPA scales, instead of requests waiting up to a minute behind one worker. |

Per-pod capacity at 1 vCPU and 1 worker, used in the replica formula:

| Node | Exports/s at saturation | Plan with (70%) | $ per 1M exports (on-demand, ap-northeast-1) |
|---|---:|---:|---:|
| amd64 c6a.xlarge | 3.3 | 2.3 | 4.05 |
| arm64 c6g.xlarge | 2.5 | 1.75 | 4.76 |

Example: a peak of 10 exports/s on amd64 needs `ceil(10 / 3.3 × 1.4) = 5` pods.

## Setup

- **Cluster:** production EKS (`ap-northeast-1`, Auto Mode, Bottlerocket, kernel 6.18), on a dedicated tainted Karpenter NodePool, so no production pod shared the test nodes. The namespace used the production Istio revision, so requests went through sidecars on both ends as in `cybereyes-db`. Everything was deleted afterwards.
- **Server:** one pod per node, CPU and memory requests equal to limits, production pool settings (`POOL_QUEUE_LIMIT=100`, 60 s acquire and rasterization timeouts), `POOL_WORK_LIMIT=40`.
- **Client:** k6 on a separate node, closed model: N clients each send their next request when the last one returns. Requests rotate through 9 combinations:
  - charts: `simple` (12 points), `heavy` (12 series × 2,000 points), `cjk` (Traditional Chinese and Japanese labels)
  - output: PNG, SVG, PDF
- **Steps:** 90 s per concurrency level after a 20 s warm-up. A run stops once errors pass 20% or p95 passes 60 s.
- **Measured:** k6 latency and errors, plus the container's cgroup every 2 s (CPU use and throttling, `memory.current`, `memory.peak`, OOM kills, Chromium processes), `kubectl top` for the sidecar, restarts.

## Results

### Multiple workers per pod hang

| Workers | Exports | Failed | Notes |
|---:|---:|---:|---|
| 1 | 10,809 | 0 | 7 configurations, including the 30 min soak |
| 2 | 2,409 | 15 | 1 and 2 vCPU |
| 4 | 2,035 | 57 | 2 and 3 vCPU |

With more than one export in flight in the same Chromium, some exports never finish their screenshot or PDF. They fail after `EXPORT_RASTERIZATION_TIMEOUT` (60 s) with `Rasterization timeout`. The failures hit every chart and every output type.

While a worker hangs, the pod sits mostly idle: at 3 vCPU with 4 workers it used 0.8–1.2 cores under load. That made it slower than one worker at 1 vCPU:

| arm64, 4Gi | 1 client | 2 | 4 | 8 | 16 |
|---|---|---|---|---|---|
| 1 vCPU, 1 worker | 2.37/s, p95 1.1 s | 2.52/s, 1.6 s | 2.49/s, 2.4 s | 2.49/s, 4.5 s | – |
| 1 vCPU, 2 workers | 2.46/s, 1.1 s | 0.86/s, 2.1 s, **2.5% failed** | 0.42/s, 61 s, **12% failed** | stopped | – |
| 2 vCPU, 2 workers | 3.90/s, 0.6 s | 2.75/s, 0.9 s, 0.6% failed | 2.89/s, 1.4 s, 1.1% failed | 5.52/s, 2.3 s | 5.36/s, 4.6 s |
| 2 vCPU, 4 workers | 3.97/s, 0.6 s | 1.82/s, 0.8 s, 1.2% failed | 1.68/s, 2.9 s, 2.6% failed | 0.94/s, 61 s, **9.6% failed** | stopped |
| 3 vCPU, 4 workers | 3.97/s, 0.5 s | 2.21/s, 0.7 s, 1.0% failed | 2.78/s, 1.5 s, 0.8% failed | 2.51/s, 3.4 s, 3.4% failed | 1.21/s, 61 s, **15% failed** |

The same hang reproduces locally with Docker on Apple Silicon, so it doesn't depend on the CPU type. Restoring the export server's default Chromium flags, which `config.json` replaces with just `--no-sandbox`, made it worse, not better (7.8% vs 1.1% failed in a 2-minute A/B test). Production already runs 1 worker; keep it that way until the cause is found upstream.

### One worker: throughput and latency

Throughput stays the same no matter how many clients are waiting; the extra clients only queue. Latency grows with the queue:

| 1 worker | CPU used | 1 client | 2 | 4 | 8 |
|---|---:|---|---|---|---|
| arm64, 0.5 vCPU | 0.50 | 1.18/s, p95 2.4 s | 1.19/s, 4.0 s | 1.17/s, 5.5 s | – |
| arm64, 1 vCPU, 1Gi | 1.00 | 2.54/s, 1.0 s | 2.57/s, 1.8 s | 2.57/s, 2.6 s | 2.48/s, 4.6 s |
| arm64, 2 vCPU | 1.55 | 3.83/s, 0.6 s | 3.96/s, 1.0 s | 4.09/s, 1.5 s | 4.02/s, 2.6 s |
| amd64, 1 vCPU | 1.00 | 3.27/s, 0.8 s | 3.38/s, 1.2 s | 3.33/s, 2.0 s | 3.29/s, 3.4 s |
| amd64, 2 vCPU | 1.60 | 5.36/s, 0.4 s | 5.53/s, 0.8 s | 5.47/s, 1.2 s | – |

- Up to 1 vCPU, throughput grows linearly with CPU. Above that, one worker uses only ~1.6 cores: 2 vCPU gives 1.6× the throughput for 2× the price. That makes 1 vCPU pods the cheapest per export, and 2 vCPU pods worth it only if you need lower latency per export.
- **Pick a latency target and read off how many requests may wait per pod:**

| p95 target | amd64 1 vCPU | arm64 1 vCPU |
|---|---|---|
| ≤ 2 s | 3.3/s with up to 4 in flight | 2.5/s with up to 2 in flight |
| ≤ 5 s | 3.3/s with up to 8 in flight (measured: 3.4 s) | 2.5/s with up to 8 in flight (measured: 4.6 s) |
| ≤ 10 s | 3.3/s with ~25 in flight (extrapolated) | 2.5/s with ~18 in flight (extrapolated) |

Throughput per pod is the same at every target, so the target only decides how much queueing per pod is tolerable. Size replicas from peak exports/s, not from the latency target.

- **Service time per chart with no queue** (1 client, p50 / p95):

| | simple | cjk | heavy | PNG | SVG | PDF |
|---|---|---|---|---|---|---|
| arm64 1 vCPU | 113 / 180 ms | 172 / 260 ms | 826 / 1215 ms | 165 / 1017 ms | 98 / 863 ms | 197 / 988 ms |
| amd64 1 vCPU | 83 / 330 ms | 115 / 289 ms | 627 / 831 ms | 117 / 793 ms | 52 / 711 ms | 201 / 851 ms |

The heavy chart costs 5–8× a simple one. If real dashboards resemble it, capacity drops toward 1–1.5 exports/s per pod, so check the real payload mix before the final replica count.

### Memory and soak

- **Steady memory with 1 worker:** 620–870 MiB, and the same with a 1Gi limit as with 4Gi. No OOM kills in any run.
- **More workers cost more memory:** ~1.1 GiB with 2 workers, ~1.6 GiB with 4.
- **30 min soak** (arm64, 1 vCPU, 1Gi, 2 clients):
  - 2.51 exports/s, about 4,500 exports, 0 failures, 0 restarts.
  - The worker was recycled about every 40 exports, ~110 times in all.
  - Memory per 5-minute window, average / max (MiB):

    | 0–5 min | 5–10 | 10–15 | 15–20 | 20–25 | 25–30 |
    |---|---|---|---|---|---|
    | 591 / 716 | 621 / 712 | 625 / 737 | 623 / 738 | 623 / 714 | 630 / 742 |

  - Cgroup peak 769 MiB; 13–14 Chromium processes throughout. No growth across recycling.
- **Istio sidecar:** 4–13m CPU and ~45 MiB at full load, negligible next to its 100m/128Mi request.

### Probes

- **Cold start:** the pod is Ready 2–7 s after the container starts, measured with a 1 s readiness probe. `/health` answers 500 until the Chromium pool is up, so readiness correctly holds traffic back. Image pull for a 1.4 GB image on a fresh node comes on top.
- **Liveness:** no restarts in any run, including runs with 16 clients queued and runs with 60 s hangs. `/health` stays fast under full CPU load, so the production liveness settings are safe.

Suggested probes:

```yaml
startupProbe:
  httpGet: { path: /health, port: 8080 }
  periodSeconds: 2
  failureThreshold: 30
readinessProbe:
  httpGet: { path: /health, port: 8080 }
  periodSeconds: 5
  timeoutSeconds: 5
livenessProbe:
  httpGet: { path: /health, port: 8080 }
  periodSeconds: 10
  timeoutSeconds: 5
  failureThreshold: 3
```

## Limits of this test

- **No real traffic data.** The export server logs at level 2 and isn't traced, so the payload mix and the peak rate are unknown. The capacity numbers assume the test's 1:1:1 mix of simple, heavy and CJK charts.
- **Closed model.** k6 clients wait for each response, so the test never overloads a pod beyond its queue. Requests arriving faster than a pod can serve queue up to `POOL_QUEUE_LIMIT`, then fail.
- **Burstable CPU not tested.** Every run had requests equal to limits. A larger limit than request lets a pod borrow idle CPU, up to ~1.6 cores, but then throughput depends on its neighbours.
- **The queueing values are derived, not measured.** The recommended timeouts and queue limit follow from the measured capacity and were not load-tested themselves.
