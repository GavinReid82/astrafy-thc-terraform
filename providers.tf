# Google provider.
#
# No default `project` is set here, because the project is itself created by
# this configuration (requirement A1). Every project-scoped resource names its
# project explicitly instead.
#
# Credentials come from Application Default Credentials: locally, the user who
# ran `gcloud auth application-default login`.

provider "google" {
  region = var.region
}
