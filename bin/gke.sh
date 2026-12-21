#!/usr/bin/env bash
# Create / scale / delete the GKE cluster.
#
#   ./bin/gke.sh create             # regional cluster: system pool + dedicated DB pool
#   ./bin/gke.sh create demo        # cheap zonal cluster, for the demo
#   ./bin/gke.sh credentials [demo] # fetch kubeconfig for an existing cluster
#   ./bin/gke.sh scale <n> [demo]   # nodes (per zone for regional DB pool)
#   ./bin/gke.sh maintenance [demo] # apply MAINTENANCE_START/END (config.sh) to an existing cluster
#   ./bin/gke.sh status
#   ./bin/gke.sh delete [demo]
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=../config.sh
source ./config.sh
require_project

# Sets MAINT_FLAGS to the gcloud flags for a daily MAINTENANCE_START..
# MAINTENANCE_END (UTC) window. Validates HH:MM format and GKE's >= 4h minimum.
# An end at/before the start means the window crosses midnight.
maintenance_flags() {
  local hhmm='^([01][0-9]|2[0-3]):[0-5][0-9]$' end_day=01
  if [[ ! "$MAINTENANCE_START" =~ $hhmm || ! "$MAINTENANCE_END" =~ $hhmm ]]; then
    echo "ERROR: MAINTENANCE_START/MAINTENANCE_END must be HH:MM (UTC), got '${MAINTENANCE_START}'/'${MAINTENANCE_END}'" >&2
    exit 1
  fi
  local sh sm eh em start_min end_min dur
  sh=$((10#${MAINTENANCE_START%:*}))
  sm=$((10#${MAINTENANCE_START#*:}))
  eh=$((10#${MAINTENANCE_END%:*}))
  em=$((10#${MAINTENANCE_END#*:}))
  start_min=$((sh * 60 + sm))
  end_min=$((eh * 60 + em))
  dur=$((end_min - start_min))
  if (( dur <= 0 )); then
    dur=$((dur + 1440))
    end_day=02
  fi
  if (( dur < 240 )); then
    echo "ERROR: GKE requires a maintenance window of at least 4h (240m), got ${dur}m (${MAINTENANCE_START}-${MAINTENANCE_END} UTC)" >&2
    exit 1
  fi
  MAINT_FLAGS=(
    "--maintenance-window-start=2000-01-01T${MAINTENANCE_START}:00Z"
    "--maintenance-window-end=2000-01-${end_day}T${MAINTENANCE_END}:00Z"
    "--maintenance-window-recurrence=FREQ=DAILY"
  )
}

create() {
  local profile="${1:-prod}"
  maintenance_flags
  if [[ "$profile" == "demo" ]]; then
    gcloud container clusters create "$GKE_CLUSTER" \
      --project "$PROJECT_ID" \
      --zone "$ZONE" \
      --machine-type "$DEMO_MACHINE_TYPE" \
      --num-nodes "$DEMO_NUM_NODES" \
      --workload-pool "${PROJECT_ID}.svc.id.goog" \
      --enable-ip-alias \
      --enable-managed-prometheus \
      "${MAINT_FLAGS[@]}"
  else
    local loc_flags=()
    if [[ -n "${NODE_LOCATIONS:-}" ]]; then
      loc_flags=(--node-locations "$NODE_LOCATIONS")
    fi

    # Create the regional cluster with an isolated default system pool for
    # kube-system, cert-manager, CNPG operator, Barman controller, PgBouncer,
    # and pgstress so non-database workloads never contend with PostgreSQL.
    echo "==> Creating regional GKE cluster ${GKE_CLUSTER} (system pool: ${SYSTEM_MACHINE_TYPE} x ${SYSTEM_NUM_NODES}/zone)"
    gcloud container clusters create "$GKE_CLUSTER" \
      --project "$PROJECT_ID" \
      --region "$REGION" \
      --release-channel "$GKE_RELEASE_CHANNEL" \
      --machine-type "$SYSTEM_MACHINE_TYPE" \
      --disk-type pd-balanced \
      --num-nodes "$SYSTEM_NUM_NODES" \
      --workload-pool "${PROJECT_ID}.svc.id.goog" \
      --enable-ip-alias \
      --enable-dataplane-v2 \
      --enable-l4-ilb-subsetting \
      --enable-shielded-nodes \
      --shielded-secure-boot \
      --shielded-integrity-monitoring \
      --enable-managed-prometheus \
      --max-surge-upgrade 1 \
      --max-unavailable-upgrade 0 \
      ${loc_flags[@]+"${loc_flags[@]}"} \
      "${MAINT_FLAGS[@]}"

    # Add the dedicated, tainted PostgreSQL node pool with static CPU manager,
    # 2MiB HugePages, THP disabled, and tuned VM dirty-page writeback sysctls.
    echo "==> Creating dedicated Postgres node pool ${PG_NODE_POOL} (${MACHINE_TYPE} x ${NUM_NODES}/zone)"
    gcloud container node-pools create "$PG_NODE_POOL" \
      --cluster "$GKE_CLUSTER" \
      --project "$PROJECT_ID" \
      --region "$REGION" \
      --machine-type "$MACHINE_TYPE" \
      --disk-type "$BOOT_DISK_TYPE" \
      --num-nodes "$NUM_NODES" \
      --node-labels "workload=postgres" \
      --node-taints "dedicated=postgres:NoSchedule" \
      --system-config-from-file "templates/gke-pg-node-config.yaml" \
      --workload-metadata=GKE_METADATA \
      --enable-gvnic \
      --shielded-secure-boot \
      --shielded-integrity-monitoring \
      --enable-autorepair \
      --enable-autoupgrade \
      --max-surge-upgrade 1 \
      --max-unavailable-upgrade 0 \
      ${loc_flags[@]+"${loc_flags[@]}"}
  fi
  credentials "$profile"
}

credentials() {
  local profile="${1:-prod}"
  if [[ "$profile" == "demo" ]]; then
    gcloud container clusters get-credentials "$GKE_CLUSTER" --project "$PROJECT_ID" --zone "$ZONE"
  else
    gcloud container clusters get-credentials "$GKE_CLUSTER" --project "$PROJECT_ID" --region "$REGION"
  fi
}

scale() {
  local nodes="$1" profile="${2:-prod}"
  if [[ ! "$nodes" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: node count must be a positive integer, got '${nodes}'" >&2
    exit 1
  fi
  if [[ "$profile" == "demo" ]]; then
    gcloud container clusters resize "$GKE_CLUSTER" \
      --project "$PROJECT_ID" --zone "$ZONE" \
      --num-nodes "$nodes" --quiet
  else
    # Always target PG_NODE_POOL explicitly so scaling works identically for
    # clusters provisioned by either bin/gke.sh or terraform/gcp/.
    gcloud container clusters resize "$GKE_CLUSTER" \
      --project "$PROJECT_ID" --region "$REGION" \
      --node-pool "$PG_NODE_POOL" \
      --num-nodes "$nodes" --quiet
  fi
}

# Re-apply MAINTENANCE_START/MAINTENANCE_END to an existing cluster.
maintenance() {
  local profile="${1:-prod}"
  maintenance_flags
  if [[ "$profile" == "demo" ]]; then
    gcloud container clusters update "$GKE_CLUSTER" --project "$PROJECT_ID" --zone "$ZONE" "${MAINT_FLAGS[@]}"
  else
    gcloud container clusters update "$GKE_CLUSTER" --project "$PROJECT_ID" --region "$REGION" "${MAINT_FLAGS[@]}"
  fi
}

status() {
  gcloud container clusters list --project "$PROJECT_ID" --filter "name=${GKE_CLUSTER}"
  kubectl get nodes -L workload -o wide 2>/dev/null || true
}

delete() {
  local profile="${1:-prod}"
  if [[ "$profile" == "demo" ]]; then
    gcloud container clusters delete "$GKE_CLUSTER" --project "$PROJECT_ID" --zone "$ZONE" --quiet
  else
    # Guard production teardown against accidental `make clean_prod` / CLI calls.
    if [[ "${FORCE_DELETE:-0}" != "1" ]]; then
      local answer
      read -r -p "This DELETES production GKE cluster '${GKE_CLUSTER}' in ${REGION}. Type the cluster name to confirm: " answer
      [[ "$answer" == "$GKE_CLUSTER" ]] || { echo "aborted"; exit 1; }
    fi
    gcloud container clusters delete "$GKE_CLUSTER" --project "$PROJECT_ID" --region "$REGION" --quiet
  fi
}

case "${1:-}" in
  create)      create "${2:-prod}" ;;
  credentials) credentials "${2:-prod}" ;;
  scale)       scale "${2:?usage: gke.sh scale <nodes-per-zone> [demo]}" "${3:-prod}" ;;
  maintenance) maintenance "${2:-prod}" ;;
  status)      status ;;
  delete)      delete "${2:-prod}" ;;
  *) echo "usage: $0 {create [demo]|credentials [demo]|scale <n> [demo]|maintenance [demo]|status|delete [demo]}" >&2; exit 1 ;;
esac
