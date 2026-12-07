# BigQuery datasets (requirement A2, decision D-04).
#
# - staging, marts:       production; written only by the deploy-on-merge workflow
# - ci_staging, ci_marts: written by the CI workflow on pull requests, so
#                         unreviewed code never touches production
#
# All are in US because the source data is in US (decision D-09).

locals {
  datasets = {
    staging    = "Production staging layer: last three months of bitcoin_cash transactions."
    marts      = "Production data marts: per-address net balance change over the staging window."
    ci_staging = "CI copy of the staging layer, written by pull-request runs."
    ci_marts   = "CI copy of the data marts, written by pull-request runs."
  }
}

resource "google_bigquery_dataset" "datasets" {
  for_each = local.datasets

  project     = google_project.thc.project_id
  dataset_id  = each.key
  description = each.value
  location    = var.location

  labels = {
    managed_by = "terraform"
    layer      = trimprefix(each.key, "ci_")
    env        = startswith(each.key, "ci_") ? "ci" : "prod"
  }

  # Refuse to destroy a dataset that still contains tables.
  delete_contents_on_destroy = false

  depends_on = [google_project_service.services]
}
