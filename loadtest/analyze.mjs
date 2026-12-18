// Summarises loadtest/results/<name>/ into Markdown tables and results/summary.json.
// Usage: node loadtest/analyze.mjs [name ...]
import { readFileSync, readdirSync, existsSync, writeFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), 'results');
const names = process.argv.slice(2).length
  ? process.argv.slice(2)
  : readdirSync(root).filter((n) => existsSync(join(root, n, 'meta.json'))).sort();

const MiB = 1024 * 1024;

function samples(file, start, end) {
  if (!existsSync(file)) return [];
  return readFileSync(file, 'utf8')
    .split('\n')
    .filter((l) => l.startsWith('ts='))
    .map((l) => Object.fromEntries(l.trim().split(/\s+/).map((kv) => kv.split('=')).map(([k, v]) => [k, Number(v)])))
    .filter((s) => s.ts >= start && s.ts <= end);
}

function cgroup(rows) {
  if (rows.length < 2) return {};
  const a = rows[0];
  const b = rows[rows.length - 1];
  const dt = b.ts - a.ts;
  return {
    cpuCores: dt > 0 ? (b.usage_usec - a.usage_usec) / 1e6 / dt : null,
    throttledPct: b.nr_periods > a.nr_periods ? (100 * (b.nr_throttled - a.nr_throttled)) / (b.nr_periods - a.nr_periods) : 0,
    memMaxMiB: Math.max(...rows.map((r) => r.mem)) / MiB,
    memPeakMiB: b.peak / MiB,
    oomKills: b.oom_kill,
    chromeMax: Math.max(...rows.map((r) => r.chrome))
  };
}

function sidecar(file) {
  if (!existsSync(file)) return {};
  const line = readFileSync(file, 'utf8').split('\n').find((l) => l.includes('istio-proxy'));
  if (!line) return {};
  const [, , cpu, mem] = line.trim().split(/\s+/);
  return { sidecarCpu: cpu, sidecarMem: mem };
}

const all = [];
for (const name of names) {
  const meta = JSON.parse(readFileSync(join(root, name, 'meta.json'), 'utf8'));
  const rows = [];
  for (const step of meta.steps) {
    const f = join(root, name, `step-${step.vus}.json`);
    if (!existsSync(f)) continue;
    let k6;
    try {
      k6 = JSON.parse(readFileSync(f, 'utf8')).metrics;
    } catch {
      continue;
    }
    const d = k6.http_req_duration.values;
    const per = {};
    for (const [k, v] of Object.entries(k6)) {
      const m = k.match(/^http_req_duration\{(payload|type):(\w+)\}$/);
      if (m) per[m[2]] = Math.round(v.values['p(95)']);
    }
    rows.push({
      vus: step.vus,
      reqs: k6.http_reqs.values.count,
      rps: k6.http_reqs.values.rate,
      p50: d.med,
      p95: d['p(95)'],
      p99: d['p(99)'],
      max: d.max,
      failPct: 100 * k6.http_req_failed.values.rate,
      p95By: per,
      restarts: step.restarts,
      lastTerminated: step.lastTerminated,
      ...cgroup(samples(join(root, name, `samples-${step.vus}.txt`), step.start, step.end)),
      ...sidecar(join(root, name, `top-${step.vus}.txt`))
    });
  }
  all.push({ ...meta, rows });
}

writeFileSync(join(root, 'summary.json'), JSON.stringify(all, null, 2));

const r = (x, n = 0) => (x === null || x === undefined || Number.isNaN(x) ? '–' : Number(x).toFixed(n));
for (const c of all) {
  console.log(`\n### ${c.name}: ${c.arch} ${c.instance}, ${c.cpu} vCPU / ${c.mem}, ${c.workers} workers, work limit ${c.workLimit}, cold start ${c.coldStartSeconds}s\n`);
  console.log('| VUs | req/s | p50 ms | p95 ms | p99 ms | max ms | fail % | CPU cores | throttled % | mem max MiB | mem peak MiB | chrome procs | sidecar | restarts |');
  console.log('|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---:|');
  for (const x of c.rows) {
    console.log(
      `| ${x.vus} | ${r(x.rps, 2)} | ${r(x.p50)} | ${r(x.p95)} | ${r(x.p99)} | ${r(x.max)} | ${r(x.failPct, 1)} | ${r(x.cpuCores, 2)} | ${r(x.throttledPct)} | ${r(x.memMaxMiB)} | ${r(x.memPeakMiB)} | ${r(x.chromeMax)} | ${x.sidecarCpu ?? '–'} ${x.sidecarMem ?? ''} | ${x.restarts}${x.lastTerminated ? ' ' + x.lastTerminated : ''} |`
    );
  }
  const by = c.rows.at(-1)?.p95By;
  if (by) console.log(`\np95 by payload/type at the last step: ${Object.entries(by).map(([k, v]) => `${k} ${v} ms`).join(', ')}`);
}
