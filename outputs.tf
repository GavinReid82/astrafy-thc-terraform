# Values the dbt repo needs as GitHub Actions variables (see README).

output "project_id" {
  description = "The new project's ID → dbt repo variable GCP_PROJECT_ID."
  value       = google_project.thc.project_id
}

output "service_account_email" {
  description = "dbt service account → dbt repo variable GCP_SERVICE_ACCOUNT."
  value       = google_service_account.dbt.email
}

output "workload_identity_provider" {
  description = "Full provider resource name → dbt repo variable GCP_WORKLOAD_IDENTITY_PROVIDER."
  value       = google_iam_workload_identity_pool_provider.github.name
}

output "datasets" {
  description = "BigQuery dataset IDs."
  value       = { for k, d in google_bigquery_dataset.datasets : k => d.dataset_id }
}

output "state_bucket" {
  description = "Bucket to put in the backend block after the first apply (D-02)."
  value       = google_storage_bucket.tfstate.name
}
