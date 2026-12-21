#!/usr/bin/env bash
# Deploy and operate the PostgreSQL cluster.
#
#   ./bin/pg.sh deploy demo      # 1 instance, no backups
#   ./bin/pg.sh deploy prod      # 3 instances across zones + GCS backups
#   ./bin/pg.sh status
#   ./bin/pg.sh password         # app user credentials
#   ./bin/pg.sh psql             # interactive/scripted psql on the current primary
#   ./bin/pg.sh scale <n>        # change instance count (read replicas)
#   ./bin/pg.sh backup           # trigger an on-demand base backup
#   ./bin/pg.sh pooler           # deploy PgBouncer in front of the primary
#   ./bin/pg.sh destroy          # delete the Cluster (requires confirmation)
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=../config.sh
source ./config.sh

ensure_namespace() {
  kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 || kubectl create namespace "$NAMESPACE"
}

deploy() {
  local profile="${1:?usage: pg.sh deploy <demo|prod>}"
  ensure_namespace
  case "$profile" in
    demo)
      render templates/pg.demo.yml | kubectl apply -f -
      ;;
    prod)
      require_project
      local pg_nodes
      pg_nodes=$(kubectl get nodes -l workload=postgres --no-headers 2>/dev/null | wc -l | tr -d ' ')
      if (( pg_nodes == 0 )); then
        echo "WARNING: no nodes labeled workload=postgres found; Postgres pods will remain Pending" >&2
        echo "         until the dedicated DB pool (${PG_NODE_POOL}) is created (./bin/gke.sh create)." >&2
      fi
      kubectl apply -f templates/storageclass.hyperdisk.yml
      # ObjectStore must exist before the cluster starts archiving WAL to it.
      render templates/backup.yml | kubectl apply -f -
      render templates/pg.prod.yml | kubectl apply -f -
      ;;
    *) echo "unknown profile: $profile (expected demo|prod)" >&2; exit 1 ;;
  esac
  echo "==> Waiting for cluster to become ready (this can take a few minutes)"
  kubectl -n "$NAMESPACE" wait --for=condition=Ready "cluster/${PG_CLUSTER}" --timeout 600s
  status
}

status() {
  kubectl -n "$NAMESPACE" get cluster "$PG_CLUSTER" -o wide
  kubectl -n "$NAMESPACE" get pods -l "cnpg.io/cluster=${PG_CLUSTER}" -o wide
  kubectl -n "$NAMESPACE" get svc -l "cnpg.io/cluster=${PG_CLUSTER}"
}

password() {
  local user pass
  user=$(kubectl -n "$NAMESPACE" get secret "${PG_CLUSTER}-app" -o jsonpath='{.data.username}' | base64 -d)
  pass=$(kubectl -n "$NAMESPACE" get secret "${PG_CLUSTER}-app" -o jsonpath='{.data.password}' | base64 -d)
  echo "host:     ${PG_CLUSTER}-rw.${NAMESPACE}.svc.cluster.local (read-write)"
  echo "          ${PG_CLUSTER}-ro.${NAMESPACE}.svc.cluster.local (read-only)"
  echo "database: app"
  echo "username: ${user}"
  echo "password: ${pass}"
}

psql_primary() {
  local primary
  primary=$(kubectl -n "$NAMESPACE" get cluster "$PG_CLUSTER" -o jsonpath='{.status.currentPrimary}')
  if [[ -z "$primary" ]]; then
    echo "ERROR: no current primary for ${PG_CLUSTER} (still bootstrapping or mid-failover?)" >&2
    exit 1
  fi
  # Only allocate a TTY when both stdin and stdout are terminals so scripted
  # callers (e.g. `stress/run.sh grant` or piped SQL in CI) do not fail.
  local exec_flags=(-i)
  if [[ -t 0 && -t 1 ]]; then
    exec_flags=(-it)
  fi
  kubectl -n "$NAMESPACE" exec "${exec_flags[@]}" "$primary" -c postgres -- psql -U postgres "$@"
}

scale() {
  local n="$1"
  if [[ ! "$n" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: instance count must be a positive integer, got '${n}'" >&2
    exit 1
  fi

  local current
  current=$(kubectl -n "$NAMESPACE" get cluster "$PG_CLUSTER" -o jsonpath='{.spec.instances}' 2>/dev/null || echo 0)
  if [[ "$current" =~ ^[0-9]+$ ]] && (( n < current )) && [[ "${FORCE_SCALE:-0}" != "1" ]]; then
    echo "WARNING: scaling ${PG_CLUSTER} DOWN from ${current} to ${n} instance(s)." >&2
    if (( n < 3 )); then
      echo "         Fewer than 3 instances reduces multi-zone HA / quorum tolerance." >&2
    fi
    local answer
    read -r -p "Type '${PG_CLUSTER}' to confirm scale-down: " answer
    [[ "$answer" == "$PG_CLUSTER" ]] || { echo "aborted"; exit 1; }
  fi

  local anti_type topo_key node_label nodes
  anti_type=$(kubectl -n "$NAMESPACE" get cluster "$PG_CLUSTER" -o jsonpath='{.spec.affinity.podAntiAffinityType}' 2>/dev/null || true)
  topo_key=$(kubectl -n "$NAMESPACE" get cluster "$PG_CLUSTER" -o jsonpath='{.spec.affinity.topologyKey}' 2>/dev/null || true)
  if [[ "$anti_type" == "required" && ( -z "$topo_key" || "$topo_key" == "kubernetes.io/hostname" ) ]]; then
    # Count only Ready nodes matching the cluster's nodeSelector (e.g.
    # workload=postgres) so dedicated system-pool nodes are not miscounted.
    node_label=$(kubectl -n "$NAMESPACE" get cluster "$PG_CLUSTER" -o jsonpath='{.spec.affinity.nodeSelector.workload}' 2>/dev/null || true)
    if [[ -n "$node_label" ]]; then
      nodes=$(kubectl get nodes -l "workload=${node_label}" --no-headers 2>/dev/null | awk '$2 ~ /^Ready/ && $2 !~ /SchedulingDisabled/ {c++} END {print c+0}')
    else
      nodes=$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 ~ /^Ready/ && $2 !~ /SchedulingDisabled/ {c++} END {print c+0}')
    fi
    if (( nodes > 0 && n > nodes )); then
      echo "ERROR: ${PG_CLUSTER} enforces required host anti-affinity (${topo_key:-kubernetes.io/hostname})," >&2
      echo "       so ${n} instances require at least ${n} Ready DB nodes (currently ${nodes})." >&2
      echo "       Scale the DB node pool first, e.g.:  ./bin/gke.sh scale $(((n + 2) / 3))" >&2
      exit 1
    fi
  fi
  kubectl -n "$NAMESPACE" patch cluster "$PG_CLUSTER" --type merge \
    -p "{\"spec\":{\"instances\":${n}}}"
  echo "==> Scaled ${PG_CLUSTER} to ${n} instances; watch with: ./bin/pg.sh status"
}

backup() {
  local name; name="${PG_CLUSTER}-manual-$(date +%Y%m%d%H%M%S)"
  kubectl -n "$NAMESPACE" apply -f - <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: ${name}
spec:
  cluster:
    name: ${PG_CLUSTER}
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
EOF
  echo "==> Backup ${name} requested; watch with: kubectl -n ${NAMESPACE} get backup ${name} -w"
}

pooler() {
  render templates/pooler.yml | kubectl apply -f -
  kubectl -n "$NAMESPACE" get pooler,pdb
}

destroy() {
  if [[ "${FORCE_DELETE:-0}" != "1" ]]; then
    local answer
    read -r -p "This DELETES Cluster '${NAMESPACE}/${PG_CLUSTER}' and its PVCs. Type the cluster name to confirm: " answer
    [[ "$answer" == "$PG_CLUSTER" ]] || { echo "aborted"; exit 1; }
  fi
  kubectl -n "$NAMESPACE" delete cluster "$PG_CLUSTER" --ignore-not-found
  echo "==> Cluster deleted. Note: Hyperdisk PVs use reclaimPolicy=Retain (prune manually if unneeded)."
  echo "    Companion resources (if deployed): ./bin/lb.sh delete, ./bin/monitoring.sh clean, Pooler, ObjectStore."
}

case "${1:-}" in
  deploy)   deploy "${2:-}" ;;
  status)   status ;;
  password) password ;;
  psql)     shift; psql_primary "$@" ;;
  scale)    scale "${2:?usage: pg.sh scale <instances>}" ;;
  backup)   backup ;;
  pooler)   pooler ;;
  destroy)  destroy ;;
  *) echo "usage: $0 {deploy <demo|prod>|status|password|psql|scale <n>|backup|pooler|destroy}" >&2; exit 1 ;;
esac
