#!/usr/bin/env bash
# Copyright 2026 Google LLC
# SPDX-License-Identifier: Apache-2.0
# One-time backup infrastructure setup: GCS bucket + Google service account
# wired to the cluster's Kubernetes service account via Workload Identity.
# Run BEFORE `./bin/pg.sh deploy prod`.
#
#   ./bin/gcs_backup.sh setup
#   ./bin/gcs_backup.sh clean    # remove bucket (and all backups!) + GSA
#
# Optional overrides:
#   GCS_LOCATION        Bucket location (default: REGION; set e.g. NAM4 or US
#                       for dual-/multi-region disaster recovery).
#   GCS_RETENTION_DAYS  If set (>0), applies a GCS bucket retention policy so
#                       even a compromised identity holding objectAdmin cannot
#                       permanently delete recent objects or noncurrent versions.
#   GCS_KMS_KEY         Optional Cloud KMS CryptoKey full resource ID for CMEK
#                       (location must match GCS_LOCATION; requires granting
#                       roles/cloudkms.cryptoKeyEncrypterDecrypter to the Cloud
#                       Storage Service Agent service-<PROJECT_NUMBER>@gs-project-accounts.iam.gserviceaccount.com).
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=../config.sh
source ./config.sh
require_project

GCS_LOCATION="${GCS_LOCATION:-$REGION}"
GCS_RETENTION_DAYS="${GCS_RETENTION_DAYS:-0}"

setup() {
  validate_kms_key GCS_KMS_KEY "$GCS_KMS_KEY"
  local err lc_tmp=""
  local kms_flags=()
  if [[ -n "${GCS_KMS_KEY:-}" ]]; then
    kms_flags=(--default-encryption-key "$GCS_KMS_KEY")
  fi
  trap 'rm -f "${lc_tmp:-}"' EXIT

  echo "==> Creating bucket gs://${GCS_BUCKET} (location: ${GCS_LOCATION})"
  if ! err=$(gcloud storage buckets create "gs://${GCS_BUCKET}" \
      --project "$PROJECT_ID" --location "$GCS_LOCATION" \
      --uniform-bucket-level-access \
      --public-access-prevention \
      ${kms_flags[@]+"${kms_flags[@]}"} 2>&1); then
    if grep -qiE 'already exists|HTTPError 409' <<<"$err"; then
      echo "    (bucket already exists)"
    else
      echo "$err" >&2; exit 1
    fi
  fi

  # Enforce Public Access Prevention, Object Versioning, and 35d noncurrent
  # expiry so deleted backups stay recoverable. Note: roles/storage.objectAdmin
  # includes storage.objects.delete on archived generations too; set
  # GCS_RETENTION_DAYS (and consider Bucket Lock) for ransomware protection.
  echo "==> Hardening gs://${GCS_BUCKET} (PAP, Object Versioning, 35d noncurrent lifecycle)"
  gcloud storage buckets update "gs://${GCS_BUCKET}" \
    --project "$PROJECT_ID" \
    --public-access-prevention \
    --versioning \
    ${kms_flags[@]+"${kms_flags[@]}"} >/dev/null

  if [[ "$GCS_RETENTION_DAYS" =~ ^[1-9][0-9]*$ ]]; then
    echo "==> Applying ${GCS_RETENTION_DAYS}d bucket retention policy on gs://${GCS_BUCKET}"
    gcloud storage buckets update "gs://${GCS_BUCKET}" \
      --project "$PROJECT_ID" \
      --retention-period="${GCS_RETENTION_DAYS}d" >/dev/null
  fi

  lc_tmp=$(mktemp)
  cat >"$lc_tmp" <<'EOF'
{"rule":[{"action":{"type":"Delete"},"condition":{"daysSinceNoncurrentTime":35,"isLive":false}}]}
EOF
  gcloud storage buckets update "gs://${GCS_BUCKET}" --project "$PROJECT_ID" --lifecycle-file="$lc_tmp" >/dev/null
  rm -f "$lc_tmp"
  lc_tmp=""

  echo "==> Creating service account ${GSA_EMAIL}"
  if ! err=$(gcloud iam service-accounts create "$GSA_NAME" \
      --project "$PROJECT_ID" --display-name "CloudNativePG backups" 2>&1); then
    if grep -qiE 'already exists|HTTPError 409' <<<"$err"; then
      echo "    (service account already exists)"
    else
      echo "$err" >&2; exit 1
    fi
  fi

  # Barman retention pruning requires object deletion rights on the bucket,
  # and barman-cloud-check-wal-archive requires storage.buckets.get (included
  # in roles/storage.legacyBucketReader, NOT in roles/storage.objectAdmin).
  # For strict multi-cluster isolation, use a dedicated GSA/bucket per cluster
  # rather than sharing this GSA with non-production restore clusters.
  echo "==> Granting objectAdmin and legacyBucketReader on the bucket"
  gcloud storage buckets add-iam-policy-binding "gs://${GCS_BUCKET}" \
    --member "serviceAccount:${GSA_EMAIL}" \
    --role roles/storage.objectAdmin >/dev/null
  gcloud storage buckets add-iam-policy-binding "gs://${GCS_BUCKET}" \
    --member "serviceAccount:${GSA_EMAIL}" \
    --role roles/storage.legacyBucketReader >/dev/null

  # CloudNativePG creates a Kubernetes SA named after the cluster; the
  # serviceAccountTemplate annotation in templates/pg.prod.yml links it to
  # this GSA, and the binding below completes the Workload Identity pair.
  echo "==> Binding Workload Identity: ${NAMESPACE}/${PG_CLUSTER} -> ${GSA_EMAIL}"
  gcloud iam service-accounts add-iam-policy-binding "$GSA_EMAIL" \
    --project "$PROJECT_ID" \
    --role roles/iam.workloadIdentityUser \
    --member "serviceAccount:${PROJECT_ID}.svc.id.goog[${NAMESPACE}/${PG_CLUSTER}]" >/dev/null

  echo "==> Backup infrastructure ready: gs://${GCS_BUCKET}"
}

clean() {
  read -r -p "This DELETES gs://${GCS_BUCKET} including all backups. Type the bucket name to confirm: " answer
  [[ "$answer" == "$GCS_BUCKET" ]] || { echo "aborted"; exit 1; }
  gcloud storage rm -r "gs://${GCS_BUCKET}" || true
  gcloud iam service-accounts delete "$GSA_EMAIL" --project "$PROJECT_ID" --quiet || true
}

case "${1:-}" in
  setup) setup ;;
  clean) clean ;;
  *) echo "usage: $0 {setup|clean}" >&2; exit 1 ;;
esac
