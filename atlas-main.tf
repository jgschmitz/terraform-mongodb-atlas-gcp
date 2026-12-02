resource "mongodbatlas_project" "atlas-project" {
  org_id = var.atlas_org_id
  name   = var.atlas_project_name
}

resource "random_password" "db-user-password" {
  length           = 16
  special          = true
  override_special = "_%@"
}

resource "mongodbatlas_database_user" "db-user" {
  username           = "galaxy-read"
  password           = random_password.db-user-password.result
  project_id         = mongodbatlas_project.atlas-project.id
  auth_database_name = "admin"

  roles {
    role_name     = "read"
    database_name = "${var.atlas_project_name}-${var.environment}-db"
  }
}

resource "mongodbatlas_project_ip_access_list" "atlas-whitelist-cidr" {
  for_each = toset(var.whitelist_list_cidr)

  project_id = mongodbatlas_project.atlas-project.id
  cidr_block = each.key
}

moved {
  from = mongodbatlas_cluster.atlas-cluster
  to   = mongodbatlas_advanced_cluster.atlas-cluster
}

resource "mongodbatlas_advanced_cluster" "atlas-cluster" {
  project_id     = mongodbatlas_project.atlas-project.id
  name           = "${var.atlas_project_name}-${var.environment}-cluster"
  cluster_type   = "REPLICASET"
  backup_enabled = true

  replication_specs = [{
    region_configs = [{
      provider_name = "GCP"
      region_name   = var.atlas_region
      priority      = 7

      electable_specs = {
        instance_size = var.cluster_instance_size_name
        node_count    = 3
      }

      auto_scaling = {
        disk_gb_enabled = true
      }
    }]
  }]
}

data "google_compute_subnetwork" "atlas_psc" {
  count = var.psc == null ? 0 : 1

  project = coalesce(var.psc.subnet_project_id, var.psc.project_id)
  region  = var.psc.region
  name    = var.psc.subnet_name
}

resource "mongodbatlas_privatelink_endpoint" "atlas_psc" {
  count = var.psc == null ? 0 : 1

  project_id           = mongodbatlas_project.atlas-project.id
  provider_name        = "GCP"
  region               = var.psc.region
  port_mapping_enabled = true
}

resource "google_compute_address" "atlas_psc" {
  count = var.psc == null ? 0 : 1

  project      = var.psc.project_id
  region       = data.google_compute_subnetwork.atlas_psc[0].region
  name         = var.psc.endpoint_name
  subnetwork   = data.google_compute_subnetwork.atlas_psc[0].self_link
  address_type = "INTERNAL"
}

resource "google_compute_forwarding_rule" "atlas_psc" {
  count = var.psc == null ? 0 : 1

  project               = google_compute_address.atlas_psc[0].project
  region                = google_compute_address.atlas_psc[0].region
  name                  = google_compute_address.atlas_psc[0].name
  network               = data.google_compute_subnetwork.atlas_psc[0].network
  ip_address            = google_compute_address.atlas_psc[0].id
  target                = one(mongodbatlas_privatelink_endpoint.atlas_psc[0].service_attachment_names)
  load_balancing_scheme = ""
}

resource "mongodbatlas_privatelink_endpoint_service" "atlas_psc" {
  count = var.psc == null ? 0 : 1

  project_id                  = mongodbatlas_privatelink_endpoint.atlas_psc[0].project_id
  private_link_id             = mongodbatlas_privatelink_endpoint.atlas_psc[0].private_link_id
  provider_name               = "GCP"
  endpoint_service_id         = google_compute_forwarding_rule.atlas_psc[0].name
  private_endpoint_ip_address = google_compute_address.atlas_psc[0].address
  gcp_project_id              = google_compute_forwarding_rule.atlas_psc[0].project
}

# Refresh the cluster connection strings after Atlas registers the forwarding rule.
data "mongodbatlas_advanced_cluster" "atlas_psc" {
  count = var.psc == null ? 0 : 1

  project_id = mongodbatlas_privatelink_endpoint_service.atlas_psc[0].project_id
  name       = mongodbatlas_advanced_cluster.atlas-cluster.name
}

output "atlas_private_srv" {
  description = "Credential-free Atlas SRV URI for the configured PSC endpoint."
  value = var.psc == null ? null : one([
    for endpoint in coalesce(data.mongodbatlas_advanced_cluster.atlas_psc[0].connection_strings.private_endpoint, []) :
    endpoint.srv_connection_string
    if contains(endpoint.endpoints[*].endpoint_id, mongodbatlas_privatelink_endpoint_service.atlas_psc[0].endpoint_service_id)
  ])
}

output "atlas_public_srv" {
  description = "Credential-free public Atlas SRV URI. Requires an allowed client IP."
  value       = mongodbatlas_advanced_cluster.atlas-cluster.connection_strings.standard_srv
}

output "atlas_db_username" {
  description = "Atlas read-only database username."
  value       = mongodbatlas_database_user.db-user.username
}

output "atlas_db_password" {
  description = "Generated Atlas database password."
  value       = random_password.db-user-password.result
  sensitive   = true
}
