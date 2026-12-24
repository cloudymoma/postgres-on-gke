# shellcheck shell=bash
# Copyright 2026 Google LLC
# SPDX-License-Identifier: Apache-2.0
# Central configuration, sourced by every script in bin/.
# Override any value via environment, e.g.:  PROJECT_ID=my-proj ./bin/demo.sh

# --- GCP ---------------------------------------------------------------
PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
REGION="${REGION:-us-central1}"
# Optional comma-separated zones for regional node pools (e.g.
# us-central1-a,us-central1-b,us-central1-c) to pin zones or bypass a zonal
# machine-type stockout. Empty lets GKE choose 3 zones in REGION.
NODE_LOCATIONS="${NODE_LOCATIONS:-}"
ZONE="${ZONE:-${REGION}-a}"                # used by the demo (zonal) cluster

# --- GKE ---------------------------------------------------------------
GKE_CLUSTER="${GKE_CLUSTER:-pg-gke}"
GKE_RELEASE_CHANNEL="${GKE_RELEASE_CHANNEL:-stable}"
# Dedicated least-privilege node service account (replaces the Compute Engine
# default SA on both system-pool and pg-nodes).
NODE_SA_NAME="${NODE_SA_NAME:-${GKE_CLUSTER}-nodes}"
NODE_SA_EMAIL="${NODE_SA_EMAIL:-${NODE_SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com}"
# Dedicated custom VPC + Private GKE Nodes + Cloud NAT (production default).
# Set PRIVATE_NODES=0 to fall back to public nodes on the default VPC.
PRIVATE_NODES="${PRIVATE_NODES:-1}"
VPC_NETWORK="${VPC_NETWORK:-${GKE_CLUSTER}-vpc}"
# Jumbo frames (8896 bytes) reduce packetization and CPU overhead for WAL
# replication, PgBouncer forwarding, and large query result sets. Override to
# 1460 if peering with 1500-MTU networks where ICMP PMTUD is blocked.
VPC_MTU="${VPC_MTU:-8896}"
VPC_SUBNET="${VPC_SUBNET:-${GKE_CLUSTER}-subnet}"
SUBNET_CIDR="${SUBNET_CIDR:-10.20.0.0/20}"
PODS_RANGE_NAME="${PODS_RANGE_NAME:-${GKE_CLUSTER}-pods}"
PODS_CIDR="${PODS_CIDR:-10.21.0.0/16}"
SERVICES_RANGE_NAME="${SERVICES_RANGE_NAME:-${GKE_CLUSTER}-services}"
SERVICES_CIDR="${SERVICES_CIDR:-10.22.0.0/20}"
MASTER_IPV4_CIDR="${MASTER_IPV4_CIDR:-172.16.0.0/28}"
CLOUD_ROUTER="${CLOUD_ROUTER:-${GKE_CLUSTER}-router}"
CLOUD_NAT="${CLOUD_NAT:-${GKE_CLUSTER}-nat}"
# Optional comma-separated CIDRs allowed to reach the GKE control plane public
# endpoint (e.g. "203.0.113.10/32,198.51.100.0/24"). Empty leaves the control
# plane endpoint reachable to authenticated kubectl clients while worker nodes
# remain private.
MASTER_AUTHORIZED_CIDRS="${MASTER_AUTHORIZED_CIDRS:-}"
# Dedicated PostgreSQL node pool (tainted dedicated=postgres:NoSchedule).
# Name matches google_container_node_pool.pg_nodes in terraform/gcp/main.tf.
PG_NODE_POOL="${PG_NODE_POOL:-pg-nodes}"
MACHINE_TYPE="${MACHINE_TYPE:-c4-highmem-4}"
# Prod DB node boot disk. C4 cannot boot from PD, so don't leave it to the API
# default. Use pd-balanced for a MACHINE_TYPE without Hyperdisk (N2, E2).
BOOT_DISK_TYPE="${BOOT_DISK_TYPE:-hyperdisk-balanced}"
NUM_NODES="${NUM_NODES:-1}"                # DB nodes per zone (regional cluster spans 3 zones)
# Separate system node pool for kube-system, cert-manager, CNPG operator,
# Barman controller, PgBouncer, and pgstress so they never contend with Postgres.
SYSTEM_MACHINE_TYPE="${SYSTEM_MACHINE_TYPE:-e2-standard-2}"
SYSTEM_NUM_NODES="${SYSTEM_NUM_NODES:-1}"  # per zone
DEMO_MACHINE_TYPE="${DEMO_MACHINE_TYPE:-e2-standard-2}"
DEMO_NUM_NODES="${DEMO_NUM_NODES:-2}"
# Daily window (UTC, HH:MM) in which GKE may auto-upgrade/repair nodes. Each
# node drain restarts or switches over one Postgres pod. GKE needs >= 4h.
MAINTENANCE_START="${MAINTENANCE_START:-02:00}"
MAINTENANCE_END="${MAINTENANCE_END:-06:00}"

# --- Optional Security Controls (NetworkPolicy & CMEK) ------------------
# Set ENABLE_NETPOL=1 (or run `./bin/pg.sh netpol`) to apply Dataplane V2
# Ingress NetworkPolicies restricting Postgres and PgBouncer traffic.
ENABLE_NETPOL="${ENABLE_NETPOL:-0}"
# Optional comma-separated Kubernetes namespaces allowed to connect to port 5432
# when NetworkPolicy is enabled (e.g. "app,orders").
NETPOL_APP_NAMESPACES="${NETPOL_APP_NAMESPACES:-}"
# Optional comma-separated external VPC client CIDRs allowed via Internal LB on
# port 5432 when NetworkPolicy is enabled (avoid overlapping PODS_CIDR).
NETPOL_CLIENT_CIDRS="${NETPOL_CLIENT_CIDRS:-}"
# Optional Cloud KMS CryptoKey full resource IDs for CMEK encryption
# (projects/<p>/locations/<loc>/keyRings/<ring>/cryptoKeys/<key>).
# Leave empty to use Google-managed encryption (default); never auto-created.
DISK_KMS_KEY="${DISK_KMS_KEY:-}"           # Hyperdisk data & WAL StorageClasses (must match REGION)
BOOT_DISK_KMS_KEY="${BOOT_DISK_KMS_KEY:-}" # GKE node boot disks (must match REGION)
GCS_KMS_KEY="${GCS_KMS_KEY:-}"             # GCS backup bucket (must match GCS_LOCATION)

# --- PostgreSQL / CloudNativePG -----------------------------------------
NAMESPACE="${NAMESPACE:-pg}"
PG_CLUSTER="${PG_CLUSTER:-pg-main}"
PG_INSTANCES="${PG_INSTANCES:-3}"
PG_IMAGE="${PG_IMAGE:-ghcr.io/cloudnative-pg/postgresql:18.6}"   # pin the minor; bump to upgrade

CNPG_VERSION="${CNPG_VERSION:-1.30.0}"
BARMAN_PLUGIN_VERSION="${BARMAN_PLUGIN_VERSION:-0.14.0}"
CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.21.1}"

# --- Backups (GCS + Workload Identity) -----------------------------------
GCS_BUCKET="${GCS_BUCKET:-${PROJECT_ID}-pg-backups}"
GSA_NAME="${GSA_NAME:-pg-backup}"
GSA_EMAIL="${GSA_EMAIL:-${GSA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com}"

export PROJECT_ID REGION ZONE GKE_CLUSTER NAMESPACE PG_CLUSTER PG_INSTANCES PG_IMAGE GCS_BUCKET GSA_EMAIL

# Render a template, substituting only our own variables (leaves any other
# `$…` in the YAML untouched).
render() {
  # shellcheck disable=SC2016
  envsubst '$PROJECT_ID $REGION $GKE_CLUSTER $NAMESPACE $PG_CLUSTER $PG_INSTANCES $PG_IMAGE $GCS_BUCKET $GSA_EMAIL' <"$1"
}

require_project() {
  if [[ -z "${PROJECT_ID}" ]]; then
    echo "ERROR: PROJECT_ID is not set and no default gcloud project is configured." >&2
    echo "Run 'gcloud config set project <id>' or export PROJECT_ID." >&2
    exit 1
  fi
}

# Validate optional Cloud KMS CryptoKey full resource path (case-sensitive).
validate_kms_key() {
  local var_name="$1" val="$2"
  [[ -z "$val" ]] && return 0
  if [[ ! "$val" =~ ^projects/[^/]+/locations/[^/]+/keyRings/[^/]+/cryptoKeys/[^/]+$ ]]; then
    echo "ERROR: ${var_name} must be a full Cloud KMS key ID (projects/<project>/locations/<location>/keyRings/<ring>/cryptoKeys/<key>), got '${val}'" >&2
    exit 1
  fi
}
