# Input variables. Real values go in terraform.tfvars, which is gitignored
# because it holds the billing account ID. See terraform.tfvars.example.

variable "project_id" {
  description = "Globally unique ID for the new GCP project (6-30 chars: lowercase letters, digits, hyphens)."
  type        = string
}

variable "project_name" {
  description = "Human-readable display name of the project."
  type        = string
  default     = "Astrafy THC"
}

variable "billing_account" {
  description = "Billing account ID to link to the project (format XXXXXX-XXXXXX-XXXXXX)."
  type        = string
}

variable "region" {
  description = "Default region for regional resources."
  type        = string
  default     = "us-central1"
}

variable "location" {
  description = <<-EOT
    Multi-region location for the BigQuery datasets and the state bucket.
    Must be "US": the source data (bigquery-public-data.crypto_bitcoin_cash) is
    in US, and a BigQuery query cannot read from one location and write to
    another (decision D-09).
  EOT
  type        = string
  default     = "US"
}

variable "github_repository" {
  description = "The dbt repository (owner/name) allowed to authenticate through Workload Identity Federation."
  type        = string
  default     = "GavinReid82/astrafy-thc-dbt"
}

variable "github_repository_owner_id" {
  description = "Numeric GitHub ID of the repository owner. Unlike a name, it cannot be reused by someone else."
  type        = string
  default     = "144469592"
}
