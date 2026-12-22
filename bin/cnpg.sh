#!/usr/bin/env bash
# Copyright 2026 Google LLC
# SPDX-License-Identifier: Apache-2.0
# Install / upgrade the CloudNativePG operator and the Barman Cloud plugin
# (backup engine). cert-manager is a prerequisite of the plugin.
#
#   ./bin/cnpg.sh install
#   ./bin/cnpg.sh status
#
# Optional supply-chain and HA overrides:
#   CERT_MANAGER_SHA256 / CNPG_SHA256 / BARMAN_PLUGIN_SHA256
#       When set, verifies the downloaded manifest's SHA-256 digest before apply.
#   OPERATOR_REPLICAS (default: 2)
#       Replica count for cnpg-controller-manager (uses leader election while
#       keeping all replicas Ready). barman-cloud stays at 1 replica because
#       plugin-barman-cloud only binds its :9090 readiness listener on the
#       elected leader, so standby replicas never pass the readiness probe.
#
# To upgrade: bump CNPG_VERSION / BARMAN_PLUGIN_VERSION / CERT_MANAGER_VERSION
# in config.sh and run `install` again — the manifests apply idempotently.
# NOTE: a new operator or plugin version triggers a rolling restart of every
# Postgres pod, ending in a switchover (seconds of write downtime). Upgrade
# in a quiet period.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=../config.sh
source ./config.sh

OPERATOR_REPLICAS="${OPERATOR_REPLICAS:-2}"

# Downloads url to a temporary file, verifies sha256 if provided, and applies
# it via Server-Side Apply (avoids the 262KB last-applied-configuration limit
# on large CRDs during upgrades).
apply_manifest() {
  local url="$1" expected_sha="${2:-}"
  local tmp=""
  tmp=$(mktemp)
  trap 'rm -f "${tmp:-}"' RETURN

  curl -fsSL "$url" -o "$tmp"
  if [[ -n "$expected_sha" ]]; then
    local actual_sha
    if command -v sha256sum >/dev/null 2>&1; then
      actual_sha=$(sha256sum "$tmp" | awk '{print $1}')
    else
      actual_sha=$(shasum -a 256 "$tmp" | awk '{print $1}')
    fi
    if [[ "$actual_sha" != "$expected_sha" ]]; then
      echo "ERROR: SHA-256 mismatch for ${url}" >&2
      echo "       expected: ${expected_sha}" >&2
      echo "       actual:   ${actual_sha}" >&2
      exit 1
    fi
  fi
  kubectl apply --server-side --force-conflicts -f "$tmp"
}

install() {
  if [[ ! "$OPERATOR_REPLICAS" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: OPERATOR_REPLICAS must be a positive integer, got '${OPERATOR_REPLICAS}'" >&2
    exit 1
  fi

  echo "==> Installing cert-manager ${CERT_MANAGER_VERSION}"
  apply_manifest \
    "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml" \
    "${CERT_MANAGER_SHA256:-}"
  for d in cert-manager cert-manager-cainjector cert-manager-webhook; do
    kubectl -n cert-manager rollout status deployment "$d" --timeout 180s
  done

  echo "==> Installing CloudNativePG operator ${CNPG_VERSION}"
  apply_manifest \
    "https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v${CNPG_VERSION}/cnpg-${CNPG_VERSION}.yaml" \
    "${CNPG_SHA256:-}"
  kubectl -n cnpg-system scale deployment cnpg-controller-manager --replicas="$OPERATOR_REPLICAS"
  kubectl -n cnpg-system rollout status deployment cnpg-controller-manager --timeout 180s

  echo "==> Installing Barman Cloud plugin ${BARMAN_PLUGIN_VERSION}"
  # The manifest holds cert-manager Certificate/Issuer objects. Right after
  # install the cert-manager webhook can be Ready but not yet serving a trusted
  # cert, so retry briefly instead of failing the whole setup.
  local url="https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/v${BARMAN_PLUGIN_VERSION}/manifest.yaml"
  local attempt
  for attempt in 1 2 3 4 5 6; do
    apply_manifest "$url" "${BARMAN_PLUGIN_SHA256:-}" && break
    if (( attempt == 6 )); then
      echo "ERROR: Barman Cloud plugin install failed after ${attempt} attempts" >&2
      exit 1
    fi
    echo "    (cert-manager webhook not ready yet; retrying in 10s)"
    sleep 10
  done
  # Keep barman-cloud at its upstream replica count (1): it only starts its
  # :9090 gRPC/readiness listener after winning the leader lease, so a 2nd
  # replica stays 0/1 Ready and causes rollout status to time out.
  kubectl -n cnpg-system rollout status deployment barman-cloud --timeout 180s

  echo "==> Done. Operator status:"
  status
}

status() {
  kubectl -n cnpg-system get deployments,pods
}

case "${1:-}" in
  install) install ;;
  status)  status ;;
  *) echo "usage: $0 {install|status}" >&2; exit 1 ;;
esac
