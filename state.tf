# Bucket for Terraform's remote state (decision D-02).
#
# It is created by the first apply (with local state). The state is then moved
# into it with `terraform init -migrate-state`; see versions.tf.

resource "google_storage_bucket" "tfstate" {
  project  = google_project.thc.project_id
  name     = "${var.project_id}-tfstate"
  location = var.location

  # IAM-only access (no per-object ACLs) and never public.
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"

  # Every write of the state keeps the previous version, which gives an undo
  # history for state.
  versioning {
    enabled = true
  }

  # Keep the 10 most recent old versions of the state; delete older ones.
  lifecycle_rule {
    condition {
      num_newer_versions = 10
      with_state         = "ARCHIVED"
    }
    action {
      type = "Delete"
    }
  }

  # The bucket holds the state of the project it lives in. Destroying it would
  # lose that state, so Terraform refuses to destroy it.
  lifecycle {
    prevent_destroy = true
  }

  depends_on = [google_project_service.services]
}
