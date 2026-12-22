#!/usr/bin/env bash
# Copyright 2026 Google LLC
# SPDX-License-Identifier: Apache-2.0
# Build the image, run a scenario as an in-cluster Job, and pull the report
# back to this machine.
#
#   ./run.sh build                          # build + push image to Artifact Registry
#   ./run.sh grant                          # one-time: GRANT pg_monitor TO app (full server stats)
#   ./run.sh run scenarios/tpcb.yaml [dir]  # run; results land in dir (default out/<name>-<timestamp>)
#   ./run.sh report out/a/results.json out/b/results.json   # compare runs -> report.html
#   ./run.sh clean                          # delete leftover pgstress Jobs/ConfigMaps
#
# Env overrides: IMAGE, IMAGE_TAG (default: git short SHA), CPU (default 1),
# CPU_REQUEST (default 500m), MEMORY (default 1Gi), KEEP=1 (don't delete the Job).
set -euo pipefail
self="$(realpath "$0")"
cd "$(dirname "$self")"
# shellcheck source=../config.sh
source ../config.sh
require_project

IMAGE_TAG="${IMAGE_TAG:-$(git rev-parse --short HEAD 2>/dev/null || echo latest)}"
IMAGE="${IMAGE:-${REGION}-docker.pkg.dev/${PROJECT_ID}/pgstress/pgstress:${IMAGE_TAG}}"
CPU="${CPU:-1}"
# Production clusters run pgstress on the dedicated system pool; lower
# CPU_REQUEST (e.g. 100m) if running on a tightly packed single-pool cluster.
CPU_REQUEST="${CPU_REQUEST:-500m}"
MEMORY="${MEMORY:-1Gi}"
export IMAGE CPU CPU_REQUEST MEMORY

build() {
  local repo_host="${REGION}-docker.pkg.dev"
  gcloud artifacts repositories describe pgstress --project "$PROJECT_ID" --location "$REGION" >/dev/null 2>&1 ||
    gcloud artifacts repositories create pgstress --project "$PROJECT_ID" --location "$REGION" \
      --repository-format docker --description "pgstress load generator"
  gcloud auth configure-docker "$repo_host" --quiet
  docker build -t "$IMAGE" .
  docker push "$IMAGE"
  echo "==> pushed $IMAGE"
}

grant() {
  local app_user
  app_user=$(kubectl -n "$NAMESPACE" get secret "${PG_CLUSTER}-app" -o jsonpath='{.data.username}' | base64 -d)
  # Escape embedded double quotes defensively before interpolating into SQL.
  app_user="${app_user//\"/\"\"}"
  ../bin/pg.sh psql -c "GRANT pg_monitor TO \"${app_user}\";"
}

run() {
  local scenario="${1:?usage: run.sh run <scenario.yaml> [outdir]}"
  local name; name=$(basename "$scenario" .yaml)
  local stamp; stamp=$(date +%Y%m%d-%H%M%S)
  local outdir="${2:-out/${name}-${stamp}}"
  # Budget: 'pgstress-' (9) + name + '-' (1) + stamp (15) must be <= 63,
  # so the name gets at most 38 chars. Normalize to RFC-1123 label characters
  # ([a-z0-9-]) so dots or spaces in filenames cannot fail Kubernetes validation.
  local safe_name
  safe_name=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9-]/-/g; s/--*/-/g; s/^-*//' | cut -c1-38 | sed 's/-*$//')
  [[ -n "$safe_name" ]] || safe_name="run"
  # Script-scoped cleanup state: EXIT traps run after run() returns, when
  # function-local variables would already be out of scope under `set -u`.
  JOB_NAME="pgstress-${safe_name}-${stamp}"
  export JOB_NAME
  _CLEANUP_FIFO_DIR=$(mktemp -d)
  local log_fifo="${_CLEANUP_FIFO_DIR}/log.fifo"
  mkfifo "$log_fifo"
  _CLEANUP_LOG_PID=""

  # Clean up the Job, scenario ConfigMap, and local log stream on exit unless KEEP=1.
  cleanup_job() {
    if [[ -n "${_CLEANUP_LOG_PID:-}" ]]; then
      kill "$_CLEANUP_LOG_PID" 2>/dev/null || true
      wait "$_CLEANUP_LOG_PID" 2>/dev/null || true
      _CLEANUP_LOG_PID=""
    fi
    if [[ -n "${_CLEANUP_FIFO_DIR:-}" ]]; then
      rm -rf "$_CLEANUP_FIFO_DIR"
      _CLEANUP_FIFO_DIR=""
    fi
    if [[ "${KEEP:-0}" != "1" && -n "${JOB_NAME:-}" ]]; then
      kubectl -n "$NAMESPACE" delete job "$JOB_NAME" --wait=false --ignore-not-found >/dev/null 2>&1 || true
      kubectl -n "$NAMESPACE" delete configmap "${JOB_NAME}-scenario" --ignore-not-found >/dev/null 2>&1 || true
    fi
  }
  trap cleanup_job EXIT

  mkdir -p "$outdir"
  kubectl -n "$NAMESPACE" create configmap "${JOB_NAME}-scenario" \
    --from-file=scenario.yaml="$scenario" --dry-run=client -o yaml |
    kubectl -n "$NAMESPACE" label --local -f - app=pgstress -o yaml |
    kubectl -n "$NAMESPACE" apply -f -
  # shellcheck disable=SC2016
  envsubst '$JOB_NAME $NAMESPACE $PG_CLUSTER $IMAGE $CPU $CPU_REQUEST $MEMORY' <k8s/job.yaml | kubectl apply -f -
  echo "==> Job ${JOB_NAME} created; waiting for pod"

  local pod=""
  for _ in $(seq 1 60); do
    pod=$(kubectl -n "$NAMESPACE" get pods -l "job-name=${JOB_NAME}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    [[ -n "$pod" ]] && break
    sleep 2
  done
  [[ -n "$pod" ]] || { echo "pod never appeared" >&2; exit 1; }
  kubectl -n "$NAMESPACE" wait --for=condition=Ready "pod/$pod" --timeout 300s

  echo "==> Streaming logs from $pod (Ctrl-C aborts and cleans up unless KEEP=1)"
  # Stream logs via a FIFO and explicitly terminate `kubectl logs -f` as soon
  # as PGSTRESS_DONE appears. A plain `kubectl logs -f | sed .../q` pipeline
  # hangs for the entire -hold window because bash waits for kubectl to exit,
  # and kubectl will not hit SIGPIPE while the pod sleeps quietly.
  local done_seen=0 retry=0 phase="" line=""
  while true; do
    if (( retry == 0 )); then
      kubectl -n "$NAMESPACE" logs -f "$pod" >"$log_fifo" 2>&1 &
    else
      kubectl -n "$NAMESPACE" logs -f --since=15s "$pod" >"$log_fifo" 2>&1 &
    fi
    _CLEANUP_LOG_PID=$!
    while IFS= read -r line; do
      printf '%s\n' "$line"
      if [[ "$line" == "PGSTRESS_DONE" ]]; then
        done_seen=1
        break
      fi
    done <"$log_fifo"
    kill "$_CLEANUP_LOG_PID" 2>/dev/null || true
    wait "$_CLEANUP_LOG_PID" 2>/dev/null || true
    _CLEANUP_LOG_PID=""
    if (( done_seen == 1 )); then
      break
    fi
    if kubectl -n "$NAMESPACE" logs "$pod" 2>/dev/null | grep -Fqx 'PGSTRESS_DONE'; then
      done_seen=1
      break
    fi
    phase=$(kubectl -n "$NAMESPACE" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    if [[ "$phase" == "Failed" || "$phase" == "Succeeded" ]]; then
      break
    fi
    retry=$((retry + 1))
    echo "    (log stream disconnected while pod is ${phase:-unknown}; reattaching...)"
    sleep 2
  done

  phase=$(kubectl -n "$NAMESPACE" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)
  if [[ "$phase" == "Failed" || "$done_seen" -ne 1 ]]; then
    echo "==> Job did not complete cleanly (phase=${phase:-unknown}); last log lines:" >&2
    kubectl -n "$NAMESPACE" logs "$pod" 2>/dev/null | tail -20 >&2 || true
    exit 1
  fi

  echo "==> Copying report to $outdir"
  kubectl -n "$NAMESPACE" exec "$pod" -- /pgstress cat /out/results.json >"$outdir/results.json.tmp"
  mv "$outdir/results.json.tmp" "$outdir/results.json"
  kubectl -n "$NAMESPACE" exec "$pod" -- /pgstress cat /out/report.html >"$outdir/report.html.tmp"
  mv "$outdir/report.html.tmp" "$outdir/report.html"

  echo "==> Done: $outdir/report.html"
}

report() {
  [[ $# -ge 1 ]] || { echo "usage: run.sh report <results.json>..."; exit 1; }
  local out; out="out/compare-$(date +%Y%m%d-%H%M%S).html"
  go run ./cmd/pgstress report -out "$out" "$@"
  echo "==> $out"
}

clean() {
  kubectl -n "$NAMESPACE" delete jobs,configmaps -l app=pgstress --ignore-not-found
}

case "${1:-}" in
  build)  build ;;
  grant)  grant ;;
  run)    shift; run "$@" ;;
  report) shift; report "$@" ;;
  clean)  clean ;;
  *) sed -n '2,12p' "$self" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
