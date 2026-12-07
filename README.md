# astrafy-thc-terraform

Terraform for Part 2 of the Astrafy take-home challenge. It creates a new Google Cloud project and everything the dbt project ([`astrafy-thc-dbt`](https://github.com/GavinReid82/astrafy-thc-dbt)) needs to transform `bigquery-public-data.crypto_bitcoin_cash.transactions`. Nothing in the project was created by hand.

## What it creates

| Resource | Name | Why |
|---|---|---|
| Project | `astrafy-thc-gr` | Requirement: a new project created with Terraform |
| APIs | BigQuery, Storage, IAM, IAM Credentials, STS, Resource Manager | Off by default in a new project; switched on here rather than in the console |
| GCS bucket | `astrafy-thc-gr-tfstate` | Remote Terraform state: versioned, never public, protected from `destroy` |
| BigQuery datasets (US) | `staging`, `marts` | Production layers; written only when a PR is merged to `main` |
| | `ci_staging`, `ci_marts` | Written by pull-request CI runs, so unreviewed code never touches production |
| Service account | `dbt-runner` | The identity dbt runs as in GitHub Actions |
| IAM | `bigquery.jobUser` on the project; `bigquery.dataEditor` on each of the 4 datasets | Least privilege: run queries, write only to our datasets |
| Workload Identity Federation | pool `github`, provider `github-oidc`, impersonation binding | GitHub Actions authenticates **without a stored key** |

## How GitHub Actions authenticates (no keys)

```
GitHub Actions job
  │ 1. GitHub issues a signed OIDC token: repository, repository_owner_id, ref, …
  ▼
Google STS (provider "github-oidc")
  │ 2. Checks the signature and the condition:
  │    repository == "GavinReid82/astrafy-thc-dbt" && repository_owner_id == "144469592"
  ▼
Service account dbt-runner
  │ 3. The federated identity impersonates it (roles/iam.workloadIdentityUser)
  ▼
Short-lived access token (~1 h) → dbt → BigQuery
```

The owner ID is public. It's checked because it is **permanent and never reused**, so another account that later registers the same repo name still can't authenticate.

## Key decisions

The full reasoning, including the alternatives and why they lost, is in [`docs/decisions.md`](docs/decisions.md).

| Decision | Choice | One-line reason |
|---|---|---|
| CI authentication | Workload Identity Federation, impersonating the SA | No long-lived key to leak, and no key stored in Terraform state |
| Terraform state | GCS bucket in the same project, set up from this config | Durable, versioned, locked; enables Terraform CI |
| IAM | `jobUser` on the project + `dataEditor` per dataset | Least privilege |
| CI isolation | Separate `ci_*` datasets; production written on merge to `main` | Unreviewed code never writes to production, and IAM stays narrow |
| Location | `US` | The source data is in US; BigQuery can't read in one location and write in another |
| Structure | One root module, raw resources, files by topic | ~20 resources: every one visible and explainable; modules at scale |
| WIF condition | Repo name + owner's numeric ID | Closes the "re-registered name" gap |

## Files

| File | Contents |
|---|---|
| `versions.tf` | Terraform / provider versions and the GCS backend |
| `providers.tf` | Google provider |
| `variables.tf` | Inputs (project ID, billing account, location, GitHub repo) |
| `project.tf` | Project and APIs |
| `state.tf` | State bucket |
| `bigquery.tf` | Datasets |
| `iam.tf` | Service account and its roles |
| `wif.tf` | Workload Identity Federation |
| `outputs.tf` | Values the dbt repo needs |

## Setup from scratch

**Prerequisites:** Terraform ≥ 1.9, `gcloud`, a billing account with room for one more linked project, and a user allowed to create projects and link billing.

```bash
gcloud auth application-default login          # Terraform runs as you
cp terraform.tfvars.example terraform.tfvars   # set project_id and billing_account
```

The state bucket is created by this config, so the first run has to use local state:

1. Comment out the `backend "gcs"` block in `versions.tf`.
2. `terraform init && terraform apply` creates the project, the bucket and everything else, with state in a local file.
3. Uncomment the backend block (set the bucket to `<project_id>-tfstate`).
4. `terraform init -migrate-state` copies the local state into GCS.
5. `terraform plan` should report **No changes**. Then delete the local `terraform.tfstate*` files.

After that, the usual `terraform plan` / `apply` work as normal against the remote state.

### What happened on the first run

The first apply failed with **"Cloud billing quota exceeded"**: the billing account already had the maximum number of projects linked. The project was created but not linked to billing, and Terraform marked it *tainted* (it would destroy and recreate it next time). After freeing a billing slot, `terraform untaint google_project.thc` turned the next plan into an **in-place update** (link billing) instead of a replacement. `deletion_policy = "PREVENT"` on the project is a further guard against a destroy-and-recreate.

## Outputs → dbt repo

Set these as **GitHub Actions variables** (not secrets; none of them is sensitive) in `astrafy-thc-dbt`:

| Output | dbt repo variable |
|---|---|
| `project_id` | `GCP_PROJECT_ID` |
| `service_account_email` | `GCP_SERVICE_ACCOUNT` |
| `workload_identity_provider` | `GCP_WORKLOAD_IDENTITY_PROVIDER` |

```bash
terraform output
```

## Limitations and next steps

- **First apply needs a person.** Something has to exist before Terraform can create a project. At scale: a bootstrap/seed project holding state and a Terraform service account for all other projects (Google's example foundation "0-bootstrap").
- **One SA for CI and deploy.** Next step: separate SAs, CI writing only to `ci_*`, deploy writing to production, each with a WIF condition on `ref` / `event_name`.
- **Single environment.** For dev / staging / prod, move to modules or one root per environment.
- **Terraform CI** (fmt, validate, plan on PRs) needs its own WIF identity with read access for `plan`.
