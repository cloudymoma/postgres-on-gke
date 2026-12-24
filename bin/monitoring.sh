#!/usr/bin/env bash
# Copyright 2026 Google LLC
# SPDX-License-Identifier: Apache-2.0
# Metrics and alerting: Google Managed Prometheus scrapes the CloudNativePG
# instance and PgBouncer pooler pods (templates/monitoring.yml) and Cloud
# Monitoring alert policies (templates/alerts/*.yml, PromQL) watch them.
#
#   ./bin/monitoring.sh setup    # PodMonitoring + alert policies (idempotent)
#   ./bin/monitoring.sh status
#   ./bin/monitoring.sh clean    # delete this cluster's alert policies + PodMonitoring
#
# ALERT_EMAIL=you@example.com ./bin/monitoring.sh setup creates (or reuses) an
# email notification channel and attaches it to BOTH new and existing policies.
# Without it, alerts only open incidents in the Cloud Monitoring console.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=../config.sh
source ./config.sh
require_project

ALERT_EMAIL="${ALERT_EMAIL:-}"

# Prints the name of an email channel for ALERT_EMAIL, creating it if needed.
email_channel() {
  local ch
  ch=$(gcloud beta monitoring channels list --project "$PROJECT_ID" \
    --filter "type=email AND labels.email_address=\"${ALERT_EMAIL}\"" \
    --format 'value(name)' | head -n 1)
  if [[ -z "$ch" ]]; then
    ch=$(gcloud beta monitoring channels create --project "$PROJECT_ID" \
      --display-name "postgres-on-gke: ${ALERT_EMAIL}" \
      --type email --channel-labels "email_address=${ALERT_EMAIL}" \
      --format 'value(name)')
  fi
  echo "$ch"
}

# Names of this GKE + Postgres cluster's alert policies.
cluster_policies() {
  gcloud monitoring policies list --project "$PROJECT_ID" \
    --filter "userLabels.gke_cluster=\"${GKE_CLUSTER}\" AND userLabels.pg_cluster=\"${PG_CLUSTER}\" AND userLabels.pg_namespace=\"${NAMESPACE}\"" \
    --format 'value(name)'
}

setup() {
  echo "==> Applying PodMonitoring for ${NAMESPACE}/${PG_CLUSTER} (instances + pooler)"
  render templates/monitoring.yml | kubectl apply -f -

  local channel=""
  local channel_flag=()
  if [[ -n "$ALERT_EMAIL" ]]; then
    channel=$(email_channel)
    channel_flag=(--notification-channels "$channel")
    echo "==> Notifying ${ALERT_EMAIL} (${channel})"
  fi

  echo "==> Creating / reconciling alert policies"
  local tmp=""
  trap 'rm -f "${tmp:-}"' EXIT

  # Map existing policy displayName -> resource name (tab-separated) so we can
  # idempotently attach ALERT_EMAIL to already-created policies on re-run.
  local existing f dn existing_name
  existing=$(gcloud monitoring policies list --project "$PROJECT_ID" \
    --format 'value[separator="\t"](displayName,name)')

  for f in templates/alerts/*.yml; do
    tmp=$(mktemp)
    render "$f" >"$tmp"
    dn=$(sed -n 's/^displayName: "\(.*\)"$/\1/p' "$tmp")
    existing_name=$(awk -F '\t' -v target="$dn" '$1 == target { print $2; exit }' <<<"$existing")
    if [[ -n "$existing_name" ]]; then
      if [[ -n "$channel" ]]; then
        gcloud monitoring policies update "$existing_name" --project "$PROJECT_ID" \
          --add-notification-channels "$channel" >/dev/null
        echo "    updated channel: ${dn}"
      else
        echo "    exists:  ${dn}"
      fi
    else
      # ${arr[@]+...}: bash 3.2 treats an empty array as unbound under set -u.
      gcloud monitoring policies create --project "$PROJECT_ID" \
        --policy-from-file "$tmp" ${channel_flag[@]+"${channel_flag[@]}"} >/dev/null
      echo "    created: ${dn}"
    fi
    rm -f "$tmp"
    tmp=""
  done
  echo "==> Done. To change alert expressions on existing policies, run clean then setup."
}

status() {
  kubectl -n "$NAMESPACE" get podmonitoring "$PG_CLUSTER" "${PG_CLUSTER}-pooler-rw" "${PG_CLUSTER}-pooler-ro"
  gcloud monitoring policies list --project "$PROJECT_ID" \
    --filter "userLabels.gke_cluster=\"${GKE_CLUSTER}\" AND userLabels.pg_cluster=\"${PG_CLUSTER}\" AND userLabels.pg_namespace=\"${NAMESPACE}\"" \
    --format 'table(displayName,severity,enabled)'
}

clean() {
  local p
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    gcloud monitoring policies delete "$p" --project "$PROJECT_ID" --quiet
  done < <(cluster_policies)
  kubectl -n "$NAMESPACE" delete podmonitoring "$PG_CLUSTER" "${PG_CLUSTER}-pooler-rw" "${PG_CLUSTER}-pooler-ro" --ignore-not-found
}

case "${1:-}" in
  setup)  setup ;;
  status) status ;;
  clean)  clean ;;
  *) echo "usage: $0 {setup|status|clean}" >&2; exit 1 ;;
esac
