# Copyright 2026 Google LLC
# SPDX-License-Identifier: Apache-2.0

# Alternative IaC path: GKE cluster (system pool + dedicated Postgres pool) +
# backup bucket + Workload Identity wiring. Equivalent to `./bin/gke.sh create`
# + `./bin/gcs_backup.sh setup`. The CloudNativePG operator and Cluster are
# still applied with the scripts (or your GitOps tool of choice) after
# `terraform apply`.

terraform {
  required_version = ">= 1.5"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 6.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

locals {
  maint_start_parts = split(":", var.maintenance_start)
  maint_end_parts   = split(":", var.maintenance_end)
  maint_start_min   = tonumber(local.maint_start_parts[0]) * 60 + tonumber(local.maint_start_parts[1])
  maint_end_min     = tonumber(local.maint_end_parts[0]) * 60 + tonumber(local.maint_end_parts[1])
  maint_raw_diff    = local.maint_end_min - local.maint_start_min
  maint_duration    = local.maint_raw_diff > 0 ? local.maint_raw_diff : local.maint_raw_diff + 1440
  maint_end_day     = local.maint_raw_diff > 0 ? "01" : "02"
}

# Dedicated least-privilege GKE node service account (replaces the Compute
# Engine default SA on both system-pool and pg-nodes).
resource "google_service_account" "gke_nodes" {
  account_id   = "${var.cluster_name}-nodes"
  display_name = "GKE nodes (${var.cluster_name})"
}

resource "google_project_iam_member" "gke_nodes_default" {
  project = var.project_id
  role    = "roles/container.defaultNodeServiceAccount"
  member  = "serviceAccount:${google_service_account.gke_nodes.email}"
}

resource "google_project_iam_member" "gke_nodes_ar_reader" {
  project = var.project_id
  role    = "roles/artifactregistry.reader"
  member  = "serviceAccount:${google_service_account.gke_nodes.email}"
}

# Dedicated custom-mode VPC, private subnet with Private Google Access, and
# Cloud Router + Cloud NAT so private nodes can pull upstream container images.
resource "google_compute_network" "pg" {
  name                    = "${var.cluster_name}-vpc"
  auto_create_subnetworks = false
  mtu                     = var.vpc_mtu
}

resource "google_compute_subnetwork" "pg" {
  name                     = "${var.cluster_name}-subnet"
  region                   = var.region
  network                  = google_compute_network.pg.id
  ip_cidr_range            = var.subnet_cidr
  private_ip_google_access = true

  secondary_ip_range {
    range_name    = "${var.cluster_name}-pods"
    ip_cidr_range = var.pods_cidr
  }

  secondary_ip_range {
    range_name    = "${var.cluster_name}-services"
    ip_cidr_range = var.services_cidr
  }
}

resource "google_compute_router" "pg" {
  name    = "${var.cluster_name}-router"
  region  = var.region
  network = google_compute_network.pg.id
}

resource "google_compute_router_nat" "pg" {
  name                               = "${var.cluster_name}-nat"
  router                             = google_compute_router.pg.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}

# Private GKE clusters only permit TCP 443 and 10250 from the master CIDR by
# default; explicitly allow CNPG (9443) and cert-manager (10250) webhooks.
resource "google_compute_firewall" "master_webhooks" {
  name        = "${var.cluster_name}-master-webhooks"
  network     = google_compute_network.pg.id
  direction   = "INGRESS"
  description = "Allow GKE control plane to reach CNPG (9443) and cert-manager (10250) admission webhooks"

  source_ranges           = [var.master_ipv4_cidr_block]
  target_service_accounts = [google_service_account.gke_nodes.email]

  allow {
    protocol = "tcp"
    ports    = ["9443", "10250"]
  }
}

resource "google_container_cluster" "pg" {
  name       = var.cluster_name
  location   = var.region
  network    = google_compute_network.pg.id
  subnetwork = google_compute_subnetwork.pg.id

  initial_node_count       = 1
  remove_default_node_pool = true

  # Use the dedicated least-privilege node SA even for the temporary initial
  # pool so orgs that disable the Compute Engine default SA can bootstrap cleanly.
  node_config {
    service_account   = google_service_account.gke_nodes.email
    boot_disk_kms_key = var.boot_disk_kms_key
    oauth_scopes      = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  # Dataplane V2 (eBPF) delivers lower pod networking overhead and native
  # Kubernetes NetworkPolicy enforcement without kube-proxy iptables chains.
  datapath_provider        = "ADVANCED_DATAPATH"
  enable_l4_ilb_subsetting = true
  enable_shielded_nodes    = true

  release_channel {
    channel = var.release_channel
  }

  workload_identity_config {
    workload_pool = "${var.project_id}.svc.id.goog"
  }

  ip_allocation_policy {
    cluster_secondary_range_name  = "${var.cluster_name}-pods"
    services_secondary_range_name = "${var.cluster_name}-services"
  }

  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = var.enable_private_endpoint
    master_ipv4_cidr_block  = var.master_ipv4_cidr_block
  }

  dynamic "master_authorized_networks_config" {
    for_each = length(var.master_authorized_cidr_blocks) > 0 ? [1] : []
    content {
      dynamic "cidr_blocks" {
        for_each = var.master_authorized_cidr_blocks
        content {
          cidr_block   = cidr_blocks.value.cidr_block
          display_name = cidr_blocks.value.display_name
        }
      }
    }
  }

  # Managed Prometheus collection, used by templates/monitoring.yml.
  monitoring_config {
    managed_prometheus {
      enabled = true
    }
  }

  # Daily window (UTC) for GKE node auto-upgrades/repairs; mirrors
  # MAINTENANCE_START/MAINTENANCE_END in config.sh. An end at/before the start
  # crosses midnight.
  maintenance_policy {
    recurring_window {
      start_time = "2000-01-01T${var.maintenance_start}:00Z"
      end_time   = "2000-01-${local.maint_end_day}T${var.maintenance_end}:00Z"
      recurrence = "FREQ=DAILY"
    }
  }

  # Blocks `terraform destroy`; set to false and apply first to tear down.
  deletion_protection = true

  depends_on = [
    google_project_iam_member.gke_nodes_default,
    google_project_iam_member.gke_nodes_ar_reader,
    google_compute_router_nat.pg,
    google_compute_firewall.master_webhooks,
  ]

  lifecycle {
    precondition {
      condition     = local.maint_duration >= 240
      error_message = "GKE requires a maintenance window of at least 4 hours (240 minutes)."
    }
  }
}

# Isolated system node pool for kube-system, cert-manager, CNPG operator,
# Barman Cloud controller, PgBouncer, and pgstress.
resource "google_container_node_pool" "system_nodes" {
  name           = "system-pool"
  cluster        = google_container_cluster.pg.id
  location       = var.region
  node_locations = length(var.node_locations) > 0 ? var.node_locations : null

  node_count = var.system_nodes_per_zone

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  upgrade_settings {
    max_surge       = 1
    max_unavailable = 0
  }

  node_config {
    machine_type      = var.system_machine_type
    disk_type         = "pd-balanced"
    service_account   = google_service_account.gke_nodes.email
    boot_disk_kms_key = var.boot_disk_kms_key

    gvnic {
      enabled = true
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }

    linux_node_config {
      cgroup_mode = "CGROUP_MODE_V2"

      sysctls = {
        "net.core.somaxconn"          = "4096"
        "net.core.netdev_max_backlog" = "16384"
        "net.core.rmem_max"           = "16777216"
        "net.core.wmem_max"           = "16777216"
        "net.ipv4.tcp_tw_reuse"       = "1"
      }
    }

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }
}

# Dedicated, tainted PostgreSQL node pool with static CPU pinning, pre-allocated
# 2MiB HugePages, THP disabled, and tuned dirty-page writeback sysctls.
# Keep aligned with templates/gke-pg-node-config.yaml and config.sh PG_NODE_POOL.
resource "google_container_node_pool" "pg_nodes" {
  name           = "pg-nodes"
  cluster        = google_container_cluster.pg.id
  location       = var.region
  node_locations = length(var.node_locations) > 0 ? var.node_locations : null

  # Per-zone count; a regional cluster spans 3 zones.
  node_count = var.nodes_per_zone

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  upgrade_settings {
    max_surge       = 1
    max_unavailable = 0
  }

  node_config {
    machine_type      = var.machine_type
    disk_type         = var.boot_disk_type
    service_account   = google_service_account.gke_nodes.email
    boot_disk_kms_key = var.boot_disk_kms_key

    labels = {
      workload = "postgres"
    }

    taint {
      key    = "dedicated"
      value  = "postgres"
      effect = "NO_SCHEDULE"
    }

    gvnic {
      enabled = true
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }

    kubelet_config {
      cpu_manager_policy = "static"
    }

    linux_node_config {
      cgroup_mode                  = "CGROUP_MODE_V2"
      transparent_hugepage_enabled = "TRANSPARENT_HUGEPAGE_ENABLED_NEVER"

      hugepages_config {
        hugepage_size_2m = var.pg_hugepage_size_2m
      }

      sysctls = {
        "net.core.somaxconn"          = "4096"
        "net.core.netdev_max_backlog" = "16384"
        "net.core.rmem_max"           = "16777216"
        "net.core.wmem_max"           = "16777216"
        "net.ipv4.tcp_tw_reuse"       = "1"
        "vm.dirty_background_bytes"   = "67108864"
        "vm.dirty_bytes"              = "536870912"
      }
    }

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }
}

resource "google_storage_bucket" "backups" {
  name                        = "${var.project_id}-pg-backups"
  location                    = coalesce(var.backup_bucket_location, var.region)
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false

  versioning {
    enabled = true
  }

  dynamic "encryption" {
    for_each = var.backup_bucket_kms_key != null ? [1] : []
    content {
      default_kms_key_name = var.backup_bucket_kms_key
    }
  }

  dynamic "retention_policy" {
    for_each = var.backup_retention_days > 0 ? [1] : []
    content {
      retention_period = var.backup_retention_days * 86400
    }
  }

  lifecycle_rule {
    action {
      type = "Delete"
    }
    condition {
      days_since_noncurrent_time = 35
      with_state                 = "ARCHIVED"
    }
  }
}

resource "google_service_account" "pg_backup" {
  account_id   = "pg-backup"
  display_name = "CloudNativePG backups"
}

resource "google_storage_bucket_iam_member" "backup_writer" {
  bucket = google_storage_bucket.backups.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.pg_backup.email}"
}

# barman-cloud-check-wal-archive calls storage.buckets.get before archiving
# WAL; roles/storage.objectAdmin alone lacks this permission and causes HTTP 403.
resource "google_storage_bucket_iam_member" "backup_bucket_reader" {
  bucket = google_storage_bucket.backups.name
  role   = "roles/storage.legacyBucketReader"
  member = "serviceAccount:${google_service_account.pg_backup.email}"
}

# Lets the cluster's Kubernetes SA (<namespace>/<cluster-name>) impersonate
# the GSA — the other half is the annotation in templates/pg.prod.yml.
resource "google_service_account_iam_member" "workload_identity" {
  service_account_id = google_service_account.pg_backup.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${var.project_id}.svc.id.goog[${var.pg_namespace}/${var.pg_cluster_name}]"
}
