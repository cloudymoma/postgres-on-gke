# Copyright 2026 Google LLC
# SPDX-License-Identifier: Apache-2.0

variable "project_id" {
  description = "GCP project ID"
  type        = string
}

variable "region" {
  description = "Region for the regional GKE cluster (and default backup bucket location)"
  type        = string
  default     = "us-central1"
}

variable "node_locations" {
  description = "Optional list of zones for regional node pools (e.g. [\"us-central1-a\", \"us-central1-b\", \"us-central1-c\"]) to pin zones or bypass zonal stockouts; empty lets GKE pick 3 zones"
  type        = list(string)
  default     = []
}

variable "backup_bucket_location" {
  description = "Optional GCS backup bucket location (e.g. NAM4 or US for dual-/multi-region DR); defaults to var.region"
  type        = string
  default     = null
}

variable "backup_retention_days" {
  description = "Optional GCS bucket retention policy in days (0 disables; >0 blocks premature deletion of backups and archived versions)"
  type        = number
  default     = 0
  validation {
    condition     = var.backup_retention_days >= 0 && floor(var.backup_retention_days) == var.backup_retention_days
    error_message = "backup_retention_days must be a non-negative integer."
  }
}

variable "boot_disk_kms_key" {
  description = "Optional Cloud KMS CryptoKey full resource ID for GKE node boot disk CMEK (must match var.region; null uses Google-managed encryption)"
  type        = string
  default     = null
  validation {
    condition     = var.boot_disk_kms_key == null || can(regex("^projects/[^/]+/locations/[^/]+/keyRings/[^/]+/cryptoKeys/[^/]+$", var.boot_disk_kms_key))
    error_message = "boot_disk_kms_key must be null or a full Cloud KMS key ID (projects/<p>/locations/<loc>/keyRings/<ring>/cryptoKeys/<key>)."
  }
}

variable "backup_bucket_kms_key" {
  description = "Optional Cloud KMS CryptoKey full resource ID for GCS backup bucket CMEK (must match bucket location; null uses Google-managed encryption)"
  type        = string
  default     = null
  validation {
    condition     = var.backup_bucket_kms_key == null || can(regex("^projects/[^/]+/locations/[^/]+/keyRings/[^/]+/cryptoKeys/[^/]+$", var.backup_bucket_kms_key))
    error_message = "backup_bucket_kms_key must be null or a full Cloud KMS key ID (projects/<p>/locations/<loc>/keyRings/<ring>/cryptoKeys/<key>)."
  }
}

variable "cluster_name" {
  description = "GKE cluster name"
  type        = string
  default     = "pg-gke"
}

variable "vpc_mtu" {
  description = "Maximum Transmission Unit in bytes for the dedicated VPC (8896 enables jumbo frames; must match config.sh VPC_MTU)"
  type        = number
  default     = 8896
  validation {
    condition     = var.vpc_mtu >= 1300 && var.vpc_mtu <= 8896 && floor(var.vpc_mtu) == var.vpc_mtu
    error_message = "vpc_mtu must be an integer between 1300 and 8896."
  }
}

variable "subnet_cidr" {
  description = "Primary IPv4 CIDR for the dedicated GKE node subnet (must match config.sh SUBNET_CIDR)"
  type        = string
  default     = "10.20.0.0/20"
}

variable "pods_cidr" {
  description = "Secondary IPv4 CIDR for GKE Pods (must match config.sh PODS_CIDR)"
  type        = string
  default     = "10.21.0.0/16"
}

variable "services_cidr" {
  description = "Secondary IPv4 CIDR for GKE Services (must match config.sh SERVICES_CIDR)"
  type        = string
  default     = "10.22.0.0/20"
}

variable "master_ipv4_cidr_block" {
  description = "Non-overlapping /28 CIDR block for the private GKE control plane (must match config.sh MASTER_IPV4_CIDR)"
  type        = string
  default     = "172.16.0.0/28"
}

variable "enable_private_endpoint" {
  description = "Disable the public GKE control plane endpoint (requires VPN/bastion inside the VPC for kubectl)"
  type        = bool
  default     = false
}

variable "master_authorized_cidr_blocks" {
  description = "Optional list of CIDRs allowed to reach the GKE control plane endpoint; empty allows authenticated kubectl access while keeping worker nodes private"
  type = list(object({
    cidr_block   = string
    display_name = optional(string)
  }))
  default = []
}

variable "release_channel" {
  description = "GKE release channel (STABLE recommended for production databases)"
  type        = string
  default     = "STABLE"
  validation {
    condition     = contains(["RAPID", "REGULAR", "STABLE", "EXTENDED"], var.release_channel)
    error_message = "release_channel must be RAPID, REGULAR, STABLE, or EXTENDED."
  }
}

variable "machine_type" {
  description = "Dedicated PostgreSQL node machine type"
  type        = string
  default     = "c4-highmem-4"
}

variable "boot_disk_type" {
  description = "Postgres node boot disk type; C4 cannot boot from PD. Use pd-balanced for a machine_type without Hyperdisk (must match config.sh BOOT_DISK_TYPE)"
  type        = string
  default     = "hyperdisk-balanced"
}

variable "nodes_per_zone" {
  description = "Postgres nodes per zone (regional cluster spans 3 zones)"
  type        = number
  default     = 1
}

variable "pg_hugepage_size_2m" {
  description = "Number of 2 MiB HugePages pre-allocated per Postgres node (3584 = 7 GiB for 6 GB shared_buffers; must match templates/gke-pg-node-config.yaml)"
  type        = number
  default     = 3584
}

variable "system_machine_type" {
  description = "Machine type for the isolated system/operator/pooler node pool"
  type        = string
  default     = "e2-standard-2"
}

variable "system_nodes_per_zone" {
  description = "System nodes per zone (regional cluster spans 3 zones)"
  type        = number
  default     = 1
}

variable "pg_namespace" {
  description = "Kubernetes namespace of the Postgres cluster (must match config.sh NAMESPACE)"
  type        = string
  default     = "pg"
}

variable "pg_cluster_name" {
  description = "CloudNativePG Cluster name (must match config.sh PG_CLUSTER)"
  type        = string
  default     = "pg-main"
}

variable "maintenance_start" {
  description = "Daily GKE maintenance window start, HH:MM UTC (must match config.sh MAINTENANCE_START)"
  type        = string
  default     = "02:00"
  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.maintenance_start))
    error_message = "maintenance_start must be HH:MM (UTC)."
  }
}

variable "maintenance_end" {
  description = "Daily GKE maintenance window end, HH:MM UTC; GKE needs at least 4h (must match config.sh MAINTENANCE_END)"
  type        = string
  default     = "06:00"
  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):[0-5][0-9]$", var.maintenance_end))
    error_message = "maintenance_end must be HH:MM (UTC)."
  }
}
