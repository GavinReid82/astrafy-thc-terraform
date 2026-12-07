# The GCP project (requirement A1) and the APIs it needs.

resource "google_project" "thc" {
  project_id      = var.project_id
  name            = var.project_name
  billing_account = var.billing_account

  # Created without an organisation or folder: this is a personal account.
  # In a company setting, `org_id` or `folder_id` would place it in the
  # organisation's hierarchy so organisation policies apply to it.

  # The provider's default ("PREVENT") refuses to delete the project on
  # `terraform destroy`, which protects against an accidental teardown.
  deletion_policy = "PREVENT"
}

# APIs are off by default in a new project. Each service the configuration
# or CI uses is switched on here rather than in the console (requirement A4).
locals {
  services = toset([
    "bigquery.googleapis.com",             # BigQuery datasets and query jobs
    "storage.googleapis.com",              # Terraform state bucket
    "iam.googleapis.com",                  # Service account and IAM
    "iamcredentials.googleapis.com",       # Short-lived SA tokens for WIF impersonation (D-01)
    "sts.googleapis.com",                  # Security Token Service: swaps the GitHub token (D-01)
    "cloudresourcemanager.googleapis.com", # Project-level IAM policy
  ])
}

resource "google_project_service" "services" {
  for_each = local.services

  project = google_project.thc.project_id
  service = each.value

  # Leave APIs on if this resource is removed, so other resources that depend
  # on them aren't broken by a partial destroy.
  disable_on_destroy = false
}
