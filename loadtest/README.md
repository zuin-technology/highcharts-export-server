# Load test

`k6/export.js` measures how many exports one export-server container serves at a given CPU, memory and pool size.

It uses a closed model: `VUS` clients POST to `/export`, each sending its next request when the last one returns. Requests rotate through three synthetic charts, each exported as PNG, SVG and PDF:

- `simple`: a 12-point line chart
- `heavy`: 12 line series of 2,000 points each
- `cjk`: a column chart with Traditional Chinese and Japanese labels

## Run

Requires Docker and `jq`. Run from the repository root.

Start a server with fixed resources and one worker:

```bash
docker run -d --pull always --name hes-loadtest --cpus 1 --memory 1536m \
  -e POOL_MIN_WORKERS=1 -e POOL_MAX_WORKERS=1 \
  public.ecr.aws/zuin/highcharts-export-server:latest
until docker exec hes-loadtest wget -qO- http://localhost:8080/health >/dev/null 2>&1; do sleep 1; done
```

Run k6 in the same network namespace:

```bash
docker run --rm -i --network container:hes-loadtest \
  -e VUS=2 -e DURATION=60s \
  grafana/k6 run -q - < loadtest/k6/export.js > summary.json
jq '.metrics | {rate: .http_reqs.values.rate, p95_ms: .http_req_duration.values["p(95)"], failed: .http_req_failed.values.rate}' summary.json
```

Clean up:

```bash
docker rm -f hes-loadtest
rm summary.json
```

| Variable | Default | Description |
|---|---|---|
| `BASE_URL` | `http://localhost:8080` | Export server to test |
| `VUS` | `1` | Concurrent clients |
| `DURATION` | `60s` | Test length |
| `PAYLOADS` | `simple,heavy,cjk` | Charts to send |
| `TYPES` | `png,svg,pdf` | Output types to request |

The summary also has latency per chart and output type, for example `http_req_duration{payload:heavy}`.

## Sizing guidance

Measured with image `2.2.0`. Results depend on your charts and hardware, so run the test with payloads like yours before sizing.

- **Run one worker per container** (`POOL_MIN_WORKERS=1`, `POOL_MAX_WORKERS=1`) and scale by adding containers. With 2 or 4 workers, some exports hung until the rasterization timeout. With one worker, 10,809 exports had no failures.
- **Give it about 1 vCPU.** One worker uses at most about 1.6 cores. At 1 vCPU it served about 2.5 exports/s on arm64 (`c6g`) and 3.3 on amd64 (`c6a`).
- **Allow at least 1 GiB of memory.** One worker peaked at 874 MiB across all runs, and memory did not grow during a 30-minute soak.
