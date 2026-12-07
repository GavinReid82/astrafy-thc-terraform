# Workload Identity Federation for GitHub Actions (decisions D-01, D-10).
#
# How a workflow run authenticates, without any stored key:
#   1. GitHub gives the job a signed OIDC token whose claims describe the run
#      (repository, repository_owner_id, ref, ...).
#   2. Google's Security Token Service (STS) checks the signature against
#      GitHub's issuer and checks `attribute_condition` below. Tokens that
#      fail are rejected.
#   3. The federated identity impersonates the dbt service account (allowed
#      by the workloadIdentityUser binding) and receives a short-lived
#      (~1 hour) access token.
#   4. dbt uses that token through Application Default Credentials.

resource "google_iam_workload_identity_pool" "github" {
  project                   = google_project.thc.project_id
  workload_identity_pool_id = "github"
  display_name              = "GitHub Actions"
  description               = "Identities from GitHub Actions OIDC tokens."

  depends_on = [google_project_service.services]
}

resource "google_iam_workload_identity_pool_provider" "github" {
  project                            = google_project.thc.project_id
  workload_identity_pool_id          = google_iam_workload_identity_pool.github.workload_identity_pool_id
  workload_identity_pool_provider_id = "github-oidc"
  display_name                       = "GitHub OIDC"

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }

  # Copies token claims into Google attributes. `google.subject` identifies
  # the caller in audit logs; `attribute.repository` is what the IAM binding
  # below matches on.
  attribute_mapping = {
    "google.subject"                = "assertion.sub"
    "attribute.repository"          = "assertion.repository"
    "attribute.repository_owner_id" = "assertion.repository_owner_id"
    "attribute.ref"                 = "assertion.ref"
  }

  # Only tokens from the dbt repo, AND owned by this numeric account ID, are
  # accepted (D-10). The name check alone could be passed by anyone who later
  # registered the same name; the owner ID is permanent and never reused, so
  # it closes that gap.
  attribute_condition = <<-EOT
    assertion.repository == "${var.github_repository}" &&
    assertion.repository_owner_id == "${var.github_repository_owner_id}"
  EOT
}

# Lets identities from the dbt repo impersonate the dbt service account. This
# is how CI keeps "using the service account provisioned by Terraform" (C2).
resource "google_service_account_iam_member" "github_wif_user" {
  service_account_id = google_service_account.dbt.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.github.name}/attribute.repository/${var.github_repository}"
}
