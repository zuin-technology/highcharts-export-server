#!/usr/bin/env bash
# Runs one server configuration through a concurrency ramp and stores the
# results under loadtest/results/<name>/.
#
# Usage: KCTX=<kube-context> loadtest/run.sh <name> <arch> <cpu> <memory> <workers> "<vus list>" [step duration] [work limit]
# Example: KCTX=my-cluster loadtest/run.sh arm-1c-w2 arm64 1 4Gi 2 "1 2 4 8 16" 90s
set -euo pipefail

: "${KCTX:?set KCTX to the kube context to test in}"
NAME=$1 ARCH=$2 CPU=$3 MEM=$4 WORKERS=$5 VUS_LIST=$6
STEP=${7:-90s}
WORK_LIMIT=${8:-40}
IMAGE=${IMAGE:-public.ecr.aws/zuin/highcharts-export-server:2.2.0}
NS=hes-loadtest
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=$HERE/results/$NAME
k() { kubectl --context "$KCTX" -n "$NS" "$@"; }

mkdir -p "$OUT"
rm -f "$OUT"/step-*.json "$OUT"/samples-*.txt "$OUT"/top-*.txt

k create configmap k6-scripts --from-file="$HERE/k6/export.js" --dry-run=client -o yaml | k apply -f - >/dev/null
k rollout status deploy/k6 --timeout=900s >/dev/null

k delete deploy hes --ignore-not-found --wait=true >/dev/null
k wait --for=delete pod -l app=hes --timeout=300s >/dev/null 2>&1 || true
export ARCH CPU MEM WORKERS WORK_LIMIT IMAGE
envsubst < "$HERE/k8s/server.yaml.tmpl" | k apply -f - >/dev/null
k rollout status deploy/hes --timeout=900s >/dev/null
POD=$(k get pod -l app=hes -o jsonpath='{.items[0].metadata.name}')
NODE=$(k get pod "$POD" -o jsonpath='{.spec.nodeName}')
INSTANCE=$(kubectl --context "$KCTX" get node "$NODE" -o jsonpath='{.metadata.labels.node\.kubernetes\.io/instance-type}')

# Cold start: from the export-server container starting to the pod turning Ready.
STARTED=$(k get pod "$POD" -o jsonpath='{.status.containerStatuses[?(@.name=="highcharts-export-server")].state.running.startedAt}')
READY=$(k get pod "$POD" -o jsonpath='{.status.conditions[?(@.type=="Ready")].lastTransitionTime}')
COLD=$(( $(date -j -u -f %Y-%m-%dT%H:%M:%SZ "$READY" +%s) - $(date -j -u -f %Y-%m-%dT%H:%M:%SZ "$STARTED" +%s) ))
echo "$NAME on $INSTANCE ($POD): ready ${COLD}s after container start"

run_k6() { # vus duration
  k exec deploy/k6 -c k6 -- k6 run -q --no-color -e BASE_URL=http://hes.$NS.svc -e VUS="$1" -e DURATION="$2" /scripts/export.js 2>/dev/null
}

sampler() { # file; cgroup counters of the export-server container every 2s
  # exec, so that killing the background job stops kubectl itself.
  exec kubectl --context "$KCTX" -n "$NS" exec "$POD" -c highcharts-export-server -- sh -c '
    cd /sys/fs/cgroup
    while true; do
      echo "ts=$(date +%s) mem=$(cat memory.current) peak=$(cat memory.peak) $(awk "{printf \"%s=%s \", \$1, \$2}" cpu.stat) oom_kill=$(awk "/^oom_kill /{print \$2}" memory.events) chrome=$(grep -l chrom /proc/[0-9]*/comm 2>/dev/null | wc -l)"
      sleep 2
    done' > "$1" 2>/dev/null
}

run_k6 1 20s > /dev/null || true

STEPS=()
for VUS in $VUS_LIST; do
  sampler "$OUT/samples-$VUS.txt" &
  SPID=$!
  T0=$(date +%s)
  run_k6 "$VUS" "$STEP" > "$OUT/step-$VUS.json" || true
  T1=$(date +%s)
  kill "$SPID" 2>/dev/null || true
  wait "$SPID" 2>/dev/null || true
  k top pod "$POD" --containers --no-headers > "$OUT/top-$VUS.txt" 2>/dev/null || true
  RESTARTS=$(k get pod "$POD" -o jsonpath='{.status.containerStatuses[?(@.name=="highcharts-export-server")].restartCount}')
  LAST=$(k get pod "$POD" -o jsonpath='{.status.containerStatuses[?(@.name=="highcharts-export-server")].lastState.terminated.reason}')
  STEPS+=("{\"vus\":$VUS,\"start\":$T0,\"end\":$T1,\"restarts\":${RESTARTS:-0},\"lastTerminated\":\"${LAST}\"}")
  SUMMARY=$(jq -r '"\(.metrics.http_reqs.values.rate|.*100|round/100) req/s, p95 \(.metrics.http_req_duration.values["p(95)"]|round) ms, failed \(.metrics.http_req_failed.values.rate*100|round)%"' "$OUT/step-$VUS.json" 2>/dev/null || echo "no summary")
  echo "  vus=$VUS: $SUMMARY, restarts=${RESTARTS:-0} ${LAST}"
  FAIL=$(jq -r '.metrics.http_req_failed.values.rate // 1' "$OUT/step-$VUS.json" 2>/dev/null || echo 1)
  P95=$(jq -r '.metrics.http_req_duration.values["p(95)"] // 999999' "$OUT/step-$VUS.json" 2>/dev/null || echo 999999)
  if awk -v f="$FAIL" -v p="$P95" 'BEGIN{exit !(f>0.2 || p>60000)}'; then
    echo "  stopping: error rate or p95 past the limit"
    break
  fi
done

jq -n --arg name "$NAME" --arg arch "$ARCH" --arg cpu "$CPU" --arg mem "$MEM" --arg instance "$INSTANCE" \
  --arg image "$IMAGE" --argjson workers "$WORKERS" --argjson workLimit "$WORK_LIMIT" --argjson cold "$COLD" \
  --arg step "$STEP" --argjson steps "[$(IFS=,; echo "${STEPS[*]}")]" \
  '{name:$name, arch:$arch, cpu:$cpu, mem:$mem, instance:$instance, image:$image, workers:$workers, workLimit:$workLimit, coldStartSeconds:$cold, step:$step, steps:$steps}' \
  > "$OUT/meta.json"
