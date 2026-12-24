#!/usr/bin/env bash
# Copyright 2026 Google LLC
# SPDX-License-Identifier: Apache-2.0
# Deploy and operate the PostgreSQL cluster.
#
#   ./bin/pg.sh deploy demo      # 1 instance, no backups
#   ./bin/pg.sh deploy prod      # 3 instances across zones + GCS backups
#   ./bin/pg.sh status
#   ./bin/pg.sh password         # app user credentials
#   ./bin/pg.sh psql             # interactive/scripted psql on the current primary
#   ./bin/pg.sh scale <n>        # change instance count (read replicas)
#   ./bin/pg.sh backup           # trigger an on-demand base backup
#   ./bin/pg.sh pooler [rw|ro|all]  # deploy PgBouncer (default: rw; ro for replicas; all for both)
#   ./bin/pg.sh netpol [delete]  # apply (or remove) Dataplane V2 Ingress NetworkPolicies
#   ./bin/pg.sh destroy          # delete the Cluster (requires confirmation)
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=../config.sh
source ./config.sh

ensure_namespace() {
  kubectl get namespace "$NAMESPACE" >/dev/null 2>&1 || kubectl create namespace "$NAMESPACE"
}

# Render Hyperdisk StorageClasses, injecting disk-encryption-kms-key only when
# DISK_KMS_KEY is set (pd.csi.storage.gke.io rejects empty CMEK parameter values).
render_storageclasses() {
  validate_kms_key DISK_KMS_KEY "$DISK_KMS_KEY"
  if [[ -z "${DISK_KMS_KEY:-}" ]]; then
    cat templates/storageclass.hyperdisk.yml
  else
    awk -v key="$DISK_KMS_KEY" '
      { print }
      /^  type: hyperdisk-balanced$/ { printf "  disk-encryption-kms-key: \"%s\"\n", key }
    ' templates/storageclass.hyperdisk.yml
  fi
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
      render_storageclasses | kubectl apply -f -
      # ObjectStore must exist before the cluster starts archiving WAL to it.
      render templates/backup.yml | kubectl apply -f -
      render templates/pg.prod.yml | kubectl apply -f -
      if [[ "${ENABLE_NETPOL:-0}" == "1" ]]; then
        netpol apply
      fi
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
  local mode="${1:-rw}"
  case "$mode" in
    rw)
      render templates/pooler.yml | kubectl apply -f -
      ;;
    ro)
      render templates/pooler-ro.yml | kubectl apply -f -
      ;;
    all)
      render templates/pooler.yml | kubectl apply -f -
      render templates/pooler-ro.yml | kubectl apply -f -
      ;;
    *)
      echo "usage: pg.sh pooler [rw|ro|all]" >&2
      exit 1
      ;;
  esac
  kubectl -n "$NAMESPACE" get pooler,pdb
}

# Render additive client-allow NetworkPolicies for NETPOL_APP_NAMESPACES and/or
# NETPOL_CLIENT_CIDRS. Emits two policies (instances + pooler) on TCP 5432.
render_client_netpol() {
  local ns_yaml="" cidr_yaml="" item
  if [[ -n "${NETPOL_APP_NAMESPACES:-}" ]]; then
    local ns_list=""
    IFS=',' read -ra _ns_arr <<<"$NETPOL_APP_NAMESPACES"
    for item in "${_ns_arr[@]}"; do
      item="${item//[[:space:]]/}"
      [[ -n "$item" ]] || continue
      if [[ ! "$item" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
        echo "ERROR: invalid Kubernetes namespace in NETPOL_APP_NAMESPACES: '${item}'" >&2
        exit 1
      fi
      ns_list="${ns_list}                  - ${item}"$'\n'
    done
    if [[ -n "$ns_list" ]]; then
      ns_yaml=$'        - namespaceSelector:\n            matchExpressions:\n              - key: kubernetes.io/metadata.name\n                operator: In\n                values:\n'"${ns_list}"
    fi
  fi

  if [[ -n "${NETPOL_CLIENT_CIDRS:-}" ]]; then
    IFS=',' read -ra _cidr_arr <<<"$NETPOL_CLIENT_CIDRS"
    for item in "${_cidr_arr[@]}"; do
      item="${item//[[:space:]]/}"
      [[ -n "$item" ]] || continue
      if [[ ! "$item" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]]; then
        echo "ERROR: invalid IPv4 CIDR in NETPOL_CLIENT_CIDRS: '${item}'" >&2
        exit 1
      fi
      if [[ "$item" == "10.0.0.0/8" || "$item" == "0.0.0.0/0" || "$item" == "$PODS_CIDR" ]]; then
        echo "WARNING: NETPOL_CLIENT_CIDRS entry '${item}' overlaps cluster PODS_CIDR (${PODS_CIDR});" >&2
        echo "         in-cluster pods in other namespaces will also match this ipBlock." >&2
      fi
      cidr_yaml="${cidr_yaml}        - ipBlock:"$'\n'"            cidr: ${item}"$'\n'
    done
  fi

  [[ -n "$ns_yaml" || -n "$cidr_yaml" ]] || return 0
  local from_block="${ns_yaml}${cidr_yaml}"
  cat <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ${PG_CLUSTER}-instances-clients
  namespace: ${NAMESPACE}
  labels:
    app.kubernetes.io/part-of: ${PG_CLUSTER}-netpol
spec:
  podSelector:
    matchLabels:
      cnpg.io/cluster: ${PG_CLUSTER}
  policyTypes:
    - Ingress
  ingress:
    - from:
${from_block}      ports:
        - protocol: TCP
          port: 5432
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: ${PG_CLUSTER}-pooler-clients
  namespace: ${NAMESPACE}
  labels:
    app.kubernetes.io/part-of: ${PG_CLUSTER}-netpol
spec:
  podSelector:
    matchExpressions:
      - key: cnpg.io/poolerName
        operator: In
        values:
          - ${PG_CLUSTER}-pooler-rw
          - ${PG_CLUSTER}-pooler-ro
  policyTypes:
    - Ingress
  ingress:
    - from:
${from_block}      ports:
        - protocol: TCP
          port: 5432
EOF
}

netpol() {
  local action="${1:-apply}"
  ensure_namespace
  case "$action" in
    apply)
      render templates/networkpolicy.yml | kubectl apply -f -
      local client_yaml
      client_yaml=$(render_client_netpol)
      if [[ -n "$client_yaml" ]]; then
        printf '%s\n' "$client_yaml" | kubectl apply -f -
      else
        kubectl -n "$NAMESPACE" delete networkpolicy \
          "${PG_CLUSTER}-instances-clients" "${PG_CLUSTER}-pooler-clients" \
          --ignore-not-found >/dev/null
      fi
      kubectl -n "$NAMESPACE" get networkpolicy -l "app.kubernetes.io/part-of=${PG_CLUSTER}-netpol"
      ;;
    delete)
      kubectl -n "$NAMESPACE" delete networkpolicy -l "app.kubernetes.io/part-of=${PG_CLUSTER}-netpol" --ignore-not-found
      ;;
    *) echo "usage: pg.sh netpol [apply|delete]" >&2; exit 1 ;;
  esac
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
  pooler)   pooler "${2:-rw}" ;;
  netpol)   netpol "${2:-apply}" ;;
  destroy)  destroy ;;
  *) echo "usage: $0 {deploy <demo|prod>|status|password|psql|scale <n>|backup|pooler [rw|ro|all]|netpol [apply|delete]|destroy}" >&2; exit 1 ;;
esac
