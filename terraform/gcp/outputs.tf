output "cluster_name" {
  value = google_container_cluster.pg.name
}

output "pg_node_pool" {
  value = google_container_node_pool.pg_nodes.name
}

output "system_node_pool" {
  value = google_container_node_pool.system_nodes.name
}

output "backup_bucket" {
  value = google_storage_bucket.backups.url
}

output "backup_gsa_email" {
  value = google_service_account.pg_backup.email
}

output "get_credentials" {
  value = "gcloud container clusters get-credentials ${google_container_cluster.pg.name} --project ${var.project_id} --region ${var.region}"
}
