# Terraform and provider versions.
#
# Pinning the provider to a minor-version range (~> 8.12) lets bug-fix and
# feature releases in but blocks the next major version, which can contain
# breaking changes. The exact version used is recorded in .terraform.lock.hcl,
# which is committed so every machine and CI run uses the same provider build.

terraform {
  required_version = ">= 1.9"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 8.12"
    }
  }

  # Remote state (decision D-02).
  #
  # On the FIRST apply this block was commented out: the state bucket did
  # not exist yet, so Terraform kept state in a local file. After that apply
  # created the bucket, this block was uncommented and the state migrated with:
  #
  #   terraform init -migrate-state
  #
  # Terraform copied the local state into GCS. A backend block cannot use
  # variables, so the bucket name is written here directly.
  #
  backend "gcs" {
    bucket = "astrafy-thc-gr-tfstate"
    prefix = "terraform/state"
  }
}
