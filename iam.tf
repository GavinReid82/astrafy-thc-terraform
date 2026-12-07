# Service account used by dbt in CI and deploy (requirement A3, decision D-03).
#
# Least privilege:
# - roles/bigquery.jobUser on the project: lets it run query jobs. Jobs run,
#   and are billed, in this project, including queries that read the public
#   dataset. The public dataset itself needs no grant: it is readable by any
#   authenticated principal.
# - roles/bigquery.dataEditor on each of OUR datasets only: create, replace and
#   read tables there, and nowhere else.
#
# The `_member` resources add one member to one role. Unlike `_binding` or
# `_policy` they never remove access that is managed elsewhere.

resource "google_service_account" "dbt" {
  project      = google_project.thc.project_id
  account_id   = "dbt-runner"
  display_name = "dbt runner (GitHub Actions)"
  description  = "Runs dbt from GitHub Actions through Workload Identity Federation."

  depends_on = [google_project_service.services]
}

resource "google_project_iam_member" "dbt_job_user" {
  project = google_project.thc.project_id
  role    = "roles/bigquery.jobUser"
  member  = "serviceAccount:${google_service_account.dbt.email}"
}

resource "google_bigquery_dataset_iam_member" "dbt_data_editor" {
  for_each = google_bigquery_dataset.datasets

  project    = google_project.thc.project_id
  dataset_id = each.value.dataset_id
  role       = "roles/bigquery.dataEditor"
  member     = "serviceAccount:${google_service_account.dbt.email}"
}
