#!/usr/bin/env bash
# Copyright 2026 Google LLC
# SPDX-License-Identifier: Apache-2.0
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

# Create and bind the dedicated least-privilege GKE node service account.
ensure_node_sa() {
  local default_sa="${GKE_CLUSTER}-nodes@${PROJECT_ID}.iam.gserviceaccount.com"
  if ! gcloud iam service-accounts describe "$NODE_SA_EMAIL" --project "$PROJECT_ID" >/dev/null 2>&1; then
    if [[ "$NODE_SA_EMAIL" != "$default_sa" && "$NODE_SA_EMAIL" != "${NODE_SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com" ]]; then
      echo "ERROR: custom NODE_SA_EMAIL '${NODE_SA_EMAIL}' does not exist in ${PROJECT_ID}." >&2
      exit 1
    fi
    echo "==> Creating least-privilege GKE node service account ${NODE_SA_EMAIL}"
    gcloud iam service-accounts create "$NODE_SA_NAME" \
      --project "$PROJECT_ID" \
      --display-name "GKE nodes (${GKE_CLUSTER})" >/dev/null
    # Wait for IAM eventual consistency before binding roles or creating nodes.
    local attempt
    for attempt in $(seq 1 15); do
      gcloud iam service-accounts describe "$NODE_SA_EMAIL" --project "$PROJECT_ID" >/dev/null 2>&1 && break
      (( attempt == 15 )) && { echo "ERROR: timed out waiting for ${NODE_SA_EMAIL}" >&2; exit 1; }
      sleep 2
    done
  fi

  echo "==> Ensuring least-privilege IAM roles on ${NODE_SA_EMAIL}"
  local role attempt
  for role in roles/container.defaultNodeServiceAccount roles/artifactregistry.reader; do
    for attempt in 1 2 3; do
      if gcloud projects add-iam-policy-binding "$PROJECT_ID" \
          --member "serviceAccount:${NODE_SA_EMAIL}" \
          --role "$role" \
          --condition=None >/dev/null 2>&1; then
        break
      fi
      (( attempt == 3 )) && { echo "ERROR: failed to bind ${role} to ${NODE_SA_EMAIL}" >&2; exit 1; }
      sleep 3
    done
  done
}

# Create dedicated custom-mode VPC, subnet (Private Google Access + secondary
# Pod/Service ranges), Cloud Router/NAT for private node egress, and the
# control-plane ingress firewall for CNPG (9443) and cert-manager (10250) webhooks.
ensure_network() {
  if [[ ! "$VPC_MTU" =~ ^[0-9]+$ ]] || (( VPC_MTU < 1300 || VPC_MTU > 8896 )); then
    echo "ERROR: VPC_MTU must be an integer between 1300 and 8896, got '${VPC_MTU}'" >&2
    exit 1
  fi
  echo "==> Ensuring dedicated VPC ${VPC_NETWORK} (MTU ${VPC_MTU}), subnet ${VPC_SUBNET}, and Cloud NAT ${CLOUD_NAT}"
  if ! gcloud compute networks describe "$VPC_NETWORK" --project "$PROJECT_ID" >/dev/null 2>&1; then
    gcloud compute networks create "$VPC_NETWORK" \
      --project "$PROJECT_ID" \
      --subnet-mode=custom \
      --mtu="$VPC_MTU" >/dev/null
  fi

  if ! gcloud compute networks subnets describe "$VPC_SUBNET" --region "$REGION" --project "$PROJECT_ID" >/dev/null 2>&1; then
    gcloud compute networks subnets create "$VPC_SUBNET" \
      --project "$PROJECT_ID" \
      --network "$VPC_NETWORK" \
      --region "$REGION" \
      --range "$SUBNET_CIDR" \
      --secondary-range "${PODS_RANGE_NAME}=${PODS_CIDR},${SERVICES_RANGE_NAME}=${SERVICES_CIDR}" \
      --enable-private-ip-google-access >/dev/null
  fi

  if ! gcloud compute routers describe "$CLOUD_ROUTER" --region "$REGION" --project "$PROJECT_ID" >/dev/null 2>&1; then
    gcloud compute routers create "$CLOUD_ROUTER" \
      --project "$PROJECT_ID" \
      --network "$VPC_NETWORK" \
      --region "$REGION" >/dev/null
  fi

  if ! gcloud compute routers nats describe "$CLOUD_NAT" --router "$CLOUD_ROUTER" --region "$REGION" --project "$PROJECT_ID" >/dev/null 2>&1; then
    gcloud compute routers nats create "$CLOUD_NAT" \
      --project "$PROJECT_ID" \
      --router "$CLOUD_ROUTER" \
      --region "$REGION" \
      --auto-allocate-nat-external-ips \
      --nat-all-subnet-ip-ranges >/dev/null
  fi

  local fw_name="${GKE_CLUSTER}-master-webhooks"
  if ! gcloud compute firewall-rules describe "$fw_name" --project "$PROJECT_ID" >/dev/null 2>&1; then
    gcloud compute firewall-rules create "$fw_name" \
      --project "$PROJECT_ID" \
      --network "$VPC_NETWORK" \
      --direction=INGRESS \
      --action=ALLOW \
      --rules=tcp:9443,tcp:10250 \
      --source-ranges="$MASTER_IPV4_CIDR" \
      --target-service-accounts="$NODE_SA_EMAIL" \
      --description="Allow GKE control plane to reach CNPG (9443) and cert-manager (10250) admission webhooks" >/dev/null
  fi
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
    validate_kms_key BOOT_DISK_KMS_KEY "$BOOT_DISK_KMS_KEY"
    ensure_node_sa
    local loc_flags=() net_flags=() auth_flags=() kms_flags=()
    if [[ -n "${NODE_LOCATIONS:-}" ]]; then
      loc_flags=(--node-locations "$NODE_LOCATIONS")
    fi
    if [[ -n "${BOOT_DISK_KMS_KEY:-}" ]]; then
      kms_flags=(--boot-disk-kms-key "$BOOT_DISK_KMS_KEY")
    fi
    if [[ "${PRIVATE_NODES}" == "1" ]]; then
      ensure_network
      net_flags=(
        --network "$VPC_NETWORK"
        --subnetwork "$VPC_SUBNET"
        --cluster-secondary-range-name "$PODS_RANGE_NAME"
        --services-secondary-range-name "$SERVICES_RANGE_NAME"
        --enable-private-nodes
        --master-ipv4-cidr "$MASTER_IPV4_CIDR"
      )
    fi
    if [[ -n "${MASTER_AUTHORIZED_CIDRS:-}" ]]; then
      auth_flags=(
        --enable-master-authorized-networks
        --master-authorized-networks "$MASTER_AUTHORIZED_CIDRS"
      )
    elif [[ "${PRIVATE_NODES}" == "1" ]]; then
      # GKE implicitly enables Master Authorized Networks with an empty CIDR
      # allowlist when --enable-private-nodes is passed, which blocks all
      # external kubectl clients. Disable explicitly unless CIDRs are supplied.
      auth_flags=(--no-enable-master-authorized-networks)
    fi

    # Create the regional cluster with an isolated default system pool for
    # kube-system, cert-manager, CNPG operator, Barman controller, PgBouncer,
    # and pgstress so non-database workloads never contend with PostgreSQL.
    echo "==> Creating regional GKE cluster ${GKE_CLUSTER} (system pool: ${SYSTEM_MACHINE_TYPE} x ${SYSTEM_NUM_NODES}/zone, private_nodes=${PRIVATE_NODES})"
    gcloud container clusters create "$GKE_CLUSTER" \
      --project "$PROJECT_ID" \
      --region "$REGION" \
      --release-channel "$GKE_RELEASE_CHANNEL" \
      --machine-type "$SYSTEM_MACHINE_TYPE" \
      --disk-type pd-balanced \
      --num-nodes "$SYSTEM_NUM_NODES" \
      --service-account "$NODE_SA_EMAIL" \
      --scopes "https://www.googleapis.com/auth/cloud-platform" \
      --system-config-from-file "templates/gke-system-node-config.yaml" \
      --enable-gvnic \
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
      ${kms_flags[@]+"${kms_flags[@]}"} \
      ${net_flags[@]+"${net_flags[@]}"} \
      ${auth_flags[@]+"${auth_flags[@]}"} \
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
      --service-account "$NODE_SA_EMAIL" \
      --scopes "https://www.googleapis.com/auth/cloud-platform" \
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
      ${kms_flags[@]+"${kms_flags[@]}"} \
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

    # Clean up dedicated VPC/NAT/firewall resources created by ensure_network.
    # Never delete the project's default VPC.
    if [[ "${PRIVATE_NODES}" == "1" && "${VPC_NETWORK}" != "default" ]]; then
      echo "==> Cleaning up dedicated network resources (${VPC_NETWORK})"
      gcloud compute firewall-rules delete "${GKE_CLUSTER}-master-webhooks" --project "$PROJECT_ID" --quiet 2>/dev/null || true
      gcloud compute routers nats delete "$CLOUD_NAT" --router "$CLOUD_ROUTER" --region "$REGION" --project "$PROJECT_ID" --quiet 2>/dev/null || true
      gcloud compute routers delete "$CLOUD_ROUTER" --region "$REGION" --project "$PROJECT_ID" --quiet 2>/dev/null || true
      gcloud compute networks subnets delete "$VPC_SUBNET" --region "$REGION" --project "$PROJECT_ID" --quiet 2>/dev/null || true
      gcloud compute networks delete "$VPC_NETWORK" --project "$PROJECT_ID" --quiet 2>/dev/null || true
    fi

    # Clean up the repo-managed node SA and its IAM bindings (never delete a
    # user-supplied custom NODE_SA_EMAIL).
    local default_sa="${GKE_CLUSTER}-nodes@${PROJECT_ID}.iam.gserviceaccount.com"
    if [[ "$NODE_SA_EMAIL" == "$default_sa" ]]; then
      echo "==> Cleaning up managed node service account ${NODE_SA_EMAIL}"
      local role
      for role in roles/container.defaultNodeServiceAccount roles/artifactregistry.reader; do
        gcloud projects remove-iam-policy-binding "$PROJECT_ID" \
          --member "serviceAccount:${NODE_SA_EMAIL}" \
          --role "$role" \
          --condition=None >/dev/null 2>&1 || true
      done
      gcloud iam service-accounts delete "$NODE_SA_EMAIL" --project "$PROJECT_ID" --quiet 2>/dev/null || true
    fi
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
