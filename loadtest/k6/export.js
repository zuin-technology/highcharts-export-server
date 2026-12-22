import http from 'k6/http';
import { check } from 'k6';

const BASE_URL = __ENV.BASE_URL || 'http://localhost:8080';
const VUS = Number(__ENV.VUS || 1);
const DURATION = __ENV.DURATION || '60s';
const PAYLOADS = (__ENV.PAYLOADS || 'simple,heavy,cjk').split(',');
const TYPES = (__ENV.TYPES || 'png,svg,pdf').split(',');

// Deterministic data so every run sends the same bytes.
function series(count, points, seed) {
  const out = [];
  for (let s = 0; s < count; s++) {
    const data = [];
    let v = 50 + s * 3;
    for (let i = 0; i < points; i++) {
      v += Math.sin((i + seed) * 0.13 + s) * 2 + ((i * 7 + s * 13) % 11) / 10 - 0.5;
      data.push(Math.round(v * 100) / 100);
    }
    out.push({ name: `Series ${s + 1}`, data });
  }
  return out;
}

const charts = {
  simple: {
    title: { text: 'Monthly events' },
    xAxis: { categories: ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'] },
    series: [{ type: 'line', name: 'Events', data: [29, 71, 106, 129, 144, 176, 135, 148, 216, 194, 95, 54] }]
  },
  heavy: {
    chart: { type: 'line', zoomType: 'x' },
    title: { text: 'Heavy: 12 series x 2000 points' },
    legend: { enabled: true },
    plotOptions: { series: { animation: false, marker: { enabled: false } } },
    series: series(12, 2000, 1)
  },
  cjk: {
    chart: { type: 'column' },
    title: { text: '各部門資安事件統計（2026 年第四季）' },
    subtitle: { text: '來源：資安監控平台・セキュリティイベント集計' },
    xAxis: { categories: ['資訊部', '財務部', '人力資源部', '研發中心', '業務部', '營運部'] },
    yAxis: { title: { text: '事件數量' } },
    series: [
      { name: '高風險', data: [12, 5, 3, 18, 7, 9] },
      { name: '中風險', data: [30, 14, 9, 41, 22, 25] },
      { name: '低風險', data: [55, 33, 21, 70, 48, 52] }
    ]
  }
};

const bodies = [];
for (const p of PAYLOADS) {
  for (const t of TYPES) {
    bodies.push({ payload: p, type: t, body: JSON.stringify({ type: t, width: 800, options: charts[p] }) });
  }
}

// Thresholds that always pass, only so the summary carries per-tag submetrics.
const thresholds = { http_req_failed: ['rate>=0'], http_req_duration: ['max>=0'] };
for (const b of bodies) {
  thresholds[`http_req_duration{payload:${b.payload}}`] = ['max>=0'];
  thresholds[`http_req_duration{type:${b.type}}`] = ['max>=0'];
}

export const options = {
  scenarios: {
    load: { executor: 'constant-vus', vus: VUS, duration: DURATION, gracefulStop: '120s' }
  },
  thresholds,
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
  discardResponseBodies: false
};

export default function () {
  const b = bodies[(__VU * 7 + __ITER) % bodies.length];
  const res = http.post(`${BASE_URL}/export`, b.body, {
    headers: { 'Content-Type': 'application/json' },
    tags: { payload: b.payload, type: b.type },
    timeout: '120s',
    responseType: 'binary'
  });
  check(res, {
    'status 200': (r) => r.status === 200,
    'non-empty body': (r) => r.body && r.body.byteLength > 200
  });
}

export function handleSummary(data) {
  return { stdout: JSON.stringify(data) };
}
