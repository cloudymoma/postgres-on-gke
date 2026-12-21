# shellcheck shell=bash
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
