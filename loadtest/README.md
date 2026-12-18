# Load test

Measures how many exports one export-server pod serves at a given CPU, memory and pool size, so Kubernetes `resources`, replica count and probes can be sized from data. The results and recommendations are in [REPORT.md](REPORT.md).

## What it does

- `k6/export.js` POSTs to `/export` with a closed model: `VUS` clients send one request after another for `DURATION`. Requests rotate through three charts and three output types:
  - `simple`: a 12-point line chart
  - `heavy`: 12 line series of 2,000 points each
  - `cjk`: a column chart with Traditional Chinese and Japanese labels
  - output as `png`, `svg` and `pdf`
  The summary carries p95 per payload and per type.
- `k8s/base.yaml` creates an isolated Karpenter NodePool (`hes-loadtest`, tainted, at most 16 vCPU), the `hes-loadtest` namespace with the same Istio revision as production, a Service, and a k6 runner Deployment. k6 and the server never share a node.
- `k8s/server.yaml.tmpl` is the server Deployment, with the production pool settings and CPU/memory requests equal to limits.
- `run.sh` deploys one configuration, records cold start, warms up for 20 s, then runs the given concurrency steps. During each step it samples the container's cgroup (`memory.current`, `memory.peak`, `cpu.stat`, `oom_kill`) and the number of Chromium processes. It stops early once errors pass 20% or p95 passes 60 s.
- `analyze.mjs` turns `results/` into Markdown tables and `results/summary.json`.

## Run

```bash
export KCTX=<kube context>
kubectl --context "$KCTX" apply -f loadtest/k8s/base.yaml
kubectl --context "$KCTX" -n hes-loadtest create configmap k6-scripts --from-file=loadtest/k6/export.js

# name, arch, cpu, memory, workers, concurrency steps, step duration, [work limit]
loadtest/run.sh a-2c-w2 arm64 2 4Gi 2 "1 2 4 8 16" 90s
node loadtest/analyze.mjs
```

Set `IMAGE` to test another tag. Clean up afterwards; deleting the NodePool removes its nodes:

```bash
kubectl --context "$KCTX" delete namespace hes-loadtest
kubectl --context "$KCTX" delete nodepool hes-loadtest
```

## Notes

- A fresh node can come up before Istio's CNI is ready. Istio then deletes the first pod scheduled there as broken, and the Deployment recreates it, so the first rollout on a new node takes longer.
- `run.sh` uses BSD `date` (macOS) to compute cold start.
