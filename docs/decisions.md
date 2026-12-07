# Part 2 (Coding): Decision Log

Format: see ../CLAUDE.md. Entries numbered D-01, D-02, ...

## D-01: GitHub Actions → GCP authentication via Workload Identity Federation
- **Status:** accepted (2026-12-07)
- **Requirement:** C2 "Authenticate with Google Cloud using the service account provisioned by Terraform"; A4 "Do not create any extra resources … manually"
- **Context:** The dbt CI workflow has to act as the Terraform-created service account (SA). Whatever credential mechanism we use must itself be created by Terraform.
- **Options considered:**
  - **A. SA key (JSON), created by Terraform, stored as a GitHub secret.** Pros: simplest, one resource and one secret. Cons: long-lived credential that is valid until rotated; private key stored in plain text in Terraform state; Google advises against it, and some organizations block key creation by policy.
  - **B. Workload Identity Federation (WIF) impersonating the SA.** Pros: no stored secret, short-lived (~1h) tokens, scoped to one repo through an attribute condition, Google and GitHub's recommended pattern, keeps the SA as the identity. Cons: about 3 more Terraform resources plus an IAM binding, more concepts to explain, harder to debug, and the Terraform repo must know the dbt repo's name.
  - **C. WIF with direct resource access (no SA).** Pros: fewest moving parts. Cons: breaks C2 (the brief requires the SA); audit logs show an external principal.
  - **D. Key created by hand with `gcloud`.** Breaks A4, and has all the downsides of A.
- **Decision:** B, WIF impersonating the Terraform SA.
- **Why (Gavin's reasoning):** It's the safest method that still meets the brief. The extra complexity is worth it to avoid a long-lived, leakable credential.
- **Why not the others:** A: a long-lived key that also leaks into Terraform state. C: breaks C2. D: breaks A4, and is still a key.
- **Consequences / risks:**
  - Terraform creates: `google_iam_workload_identity_pool`, `google_iam_workload_identity_pool_provider` (GitHub OIDC issuer `https://token.actions.githubusercontent.com`, attribute mapping, an `attribute_condition` limited to the dbt repo), and `google_service_account_iam_member` (`roles/iam.workloadIdentityUser` for `principalSet://…/attribute.repository/<owner>/<dbt-repo>`). The IAM Credentials API must be enabled, also through Terraform.
  - The workflow needs `permissions: id-token: write` and `google-github-actions/auth` with `workload_identity_provider` + `service_account`.
  - The Terraform repo depends on the dbt repo's name (owner/repo). Renaming the repo breaks auth until Terraform is re-applied.
  - PRs from forks get no OIDC token, so CI won't authenticate on them. That's acceptable here, because it also prevents untrusted code from running as the SA.
  - Debugging is harder: errors from the token exchange are less clear than a bad key.
- **Likely interview question:** "Walk me through what happens when the job authenticates." Key points:
  1. GitHub issues a signed OIDC JWT for the job, carrying claims such as `repository` and `ref`.
  2. Google's Security Token Service checks the token against the provider's issuer and attribute condition, then returns a federated token.
  3. The federated token impersonates the SA through `workloadIdentityUser` and receives a short-lived access token.
  4. dbt uses that token through Application Default Credentials.

  No secret is stored anywhere.

## D-02: Terraform state in a GCS backend, set up from the same config
- **Status:** accepted (2026-12-07)
- **Requirement:** A1 "Create a new Google Cloud project using Terraform"; A4 "use Terraform to create [extra resources]"; the guideline "Automation is key"
- **Context:** Terraform creates the project itself, so no GCP storage for state can exist before the first apply. Any state bucket has to be created by Terraform (A4).
- **Options considered:**
  - **A. Local state (gitignored file).** Pros: no setup, nothing extra to create; with WIF (D-01) the state holds no private keys. Cons: lost if the laptop dies, no locking, no CI, poor fit with GitOps.
  - **B. GCS backend set up from the same config.** First apply with local state creates the project + state bucket, then add `backend "gcs"` and run `terraform init -migrate-state`. Pros: durable, versioned, native locking, enables Terraform CI, one repo / one project. Cons: a documented two-step setup; the bucket lives in the project it manages, which complicates destroy.
  - **C. Separate bootstrap config with a seed project + state bucket.** Pros: clean separation, the standard at scale (Google's example foundation "0-bootstrap"). Cons: a second project and config the brief didn't ask for; too much here.
  - **D. HCP Terraform free tier.** Pros: remote state and locking with no setup. Cons: SaaS outside GCP, extra account, moves away from GCP / open source.
- **Decision:** B.
- **Why (Gavin's reasoning):** Durable remote state with locking, and it makes CI for the Terraform repo possible.
- **Why not the others:** A: fragile, no locking, blocks CI. C: too much for one project. D: adds a non-GCP SaaS dependency.
- **Consequences / risks:**
  - The README must document the setup: (1) `terraform apply` with local state → (2) uncomment/add `backend "gcs" { bucket = "<name>", prefix = "terraform/state" }` → (3) `terraform init -migrate-state` → (4) delete the local state file.
  - Bucket settings: versioning on (state history and recovery), uniform bucket-level access, `lifecycle { prevent_destroy = true }`.
  - The bucket is inside the project it manages: a full `terraform destroy` is blocked on purpose and needs state moved out (or `prevent_destroy` removed) first.
  - Backend blocks can't use variables, so the bucket name is hard-coded or passed with `-backend-config`.
  - Terraform CI will need its own identity (a separate WIF binding / SA with plan permissions). That's a later decision.
- **Likely interview question:** "How did you create a project with Terraform *and* keep its state in that project?" Key points: start with local state, create the bucket, migrate the state into it with `init -migrate-state`. It's a deliberate chicken-and-egg solution, and at scale I'd move to a separate bootstrap project (option C).

## D-03: SA permissions: jobUser on the project, dataEditor on only the two datasets
- **Status:** accepted (2026-12-07). Extended by D-04: the same `dataEditor` binding also applies to the `ci_staging` and `ci_marts` datasets.
- **Requirement:** A3 "Provision a service account with the necessary BigQuery permissions"
- **Context:** dbt must (1) run query jobs in our project, which is where reads of the public dataset are billed, and (2) create, replace and read tables in the staging and marts datasets. Terraform creates the datasets (A2), so dbt doesn't need to create datasets.
- **Options considered:**
  - **A. `roles/bigquery.admin` on the project.** Pros: never fails on permissions. Cons: can delete datasets and change their permissions; a compromised CI run puts the whole warehouse at risk.
  - **B. `jobUser` + `dataEditor` on the project.** Pros: simple; covers future datasets. Cons: write access to every dataset, including ones dbt should never touch.
  - **C. `jobUser` on the project + `dataEditor` on the staging and marts datasets only.** Pros: least privilege with predefined roles; clear in Terraform. Cons: each new dataset needs a binding; blocks dataset-per-PR CI unless widened.
  - **D. A custom role with exactly the permissions needed.** Pros: the tightest possible. Cons: maintenance burden, can break silently, small gain over C.
- **Decision:** C.
- **Why (Gavin's reasoning):** Least privilege. The SA can write only to the two datasets dbt owns.
- **Why not the others:** A: far too broad for a CI identity. B: write access beyond dbt's scope. D: complexity and maintenance for little extra security.
- **Consequences / risks:**
  - Terraform: `google_project_iam_member` (`roles/bigquery.jobUser`) + `google_bigquery_dataset_iam_member` × 2 (`roles/bigquery.dataEditor`).
  - Use the `_member` resources (adds one member to a role) rather than `_binding` (owns every member of one role) or `_policy` (owns the whole policy), so bindings managed elsewhere aren't overwritten.
  - Reading `bigquery-public-data` needs no grant; the public dataset is readable by any authenticated principal.
  - A dataset-per-PR CI pattern would need dataset creation (e.g. `bigquery.user` on the project). Revisit if open question 7 chooses it.
- **Likely interview question:** "Why can your SA read the public dataset without any role on it, and who pays for the query?" Key points: the public dataset grants read access to all authenticated users; the query *job* runs in our project, which is why the SA needs `jobUser` there; the bytes scanned are billed to our project, which is why the 3-month filter and partition pruning matter.

## D-04: CI writes to Terraform-created CI datasets; production is deployed on merge to main
- **Status:** accepted (2026-12-07)
- **Requirement:** C1–C4 (dbt runs on PR open / push); the requirement for "a high focus on GitOps and DataOps"; must stay consistent with D-03 (least privilege)
- **Context:** The workflow runs `dbt run` on every PR, before review and merge. If it writes to the production staging/marts tables, unreviewed code changes production data. Taken literally, the brief only describes PR runs.
- **Options considered:**
  - **A. CI writes to the production `staging`/`marts` datasets.** Pros: simplest, the literal reading of the brief, no changes to D-03. Cons: unmerged PRs overwrite production; concurrent PRs overwrite each other; rejected changes stay in production.
  - **B. A new dataset per PR, dropped on PR close.** Pros: full isolation, standard at scale. Cons: the SA needs dataset-create rights on the project (reverses D-03); needs a cleanup workflow; orphaned datasets if cleanup fails; most moving parts.
  - **C. Fixed CI datasets (`ci_staging`, `ci_marts`) created by Terraform; dbt `ci` target.** Pros: production isolated from unreviewed code; keeps D-03's least privilege; no cleanup. Cons: concurrent PRs share the CI area; two extra datasets; production must be filled separately.
  - **D. Slim CI (`state:modified+ --defer`).** Pros: cheapest and fastest at scale. Cons: needs a stored production manifest; almost no benefit with two models.
- **Decision:** C, plus a deploy-on-merge workflow (`push` to `main` → `dbt run --target prod`).
- **Why (Gavin's reasoning):** It protects production from unreviewed code and keeps the least-privilege design from D-03.
- **Why not the others:** A: unreviewed code reaches production. B: needs project-wide dataset creation and cleanup machinery. D: a scale optimisation with no benefit here (kept as a "what next").
- **Consequences / risks:**
  - Terraform: 4 datasets (`staging`, `marts`, `ci_staging`, `ci_marts`), with the SA given `dataEditor` on each (extends D-03).
  - dbt `profiles.yml` has `ci` and `prod` targets with different datasets. Staging and marts both need a custom schema per target (e.g. a `generate_schema_name` override, or target-aware `+schema` config), so that `ci` writes to `ci_*` and `prod` writes to the production datasets. **To design when building dbt.**
  - Two workflows: `ci.yml` (`pull_request`: opened, synchronize, reopened → target `ci`) and `deploy.yml` (`push` to `main` → target `prod`). Both authenticate through WIF (D-01).
  - A `concurrency` group on the CI workflow, so overlapping PR runs don't conflict in the shared CI datasets.
  - Merge = deploy: production only ever reflects code on `main`, which is the GitOps principle.
  - Both workflows re-scan 3 months of `transactions`. Dry-run to confirm the bytes scanned fit the free tier.
  - Possible future step: separate SAs for CI and deploy (CI SA with no write access to production). For now one SA, as the brief specifies.
- **Likely interview question:** "The brief only asked for dbt to run on PRs. Why did you add datasets and a second workflow?" Key points: running unreviewed code against production tables goes against DataOps; separate CI datasets isolate it without widening IAM; merge-to-main deploy makes git the source of truth for what's in production. Dataset-per-PR (B) is the next step for a team; slim CI (D) for scale.

## D-05: "Last three months" measured from the newest partition, looked up from metadata when dbt compiles
- **Status:** accepted (2026-12-07). The exact window definition (calendar months vs days, handling of the partial newest month) is settled when the model is built.
- **Requirement:** B1 "Materialize a staging table … that only selects the last three months of data"; the brief's note that 3 months stays in the free tier
- **Context (checked 2026-12-07 with `bq show` and free dry runs):**
  - `transactions`: ~391M rows, ~1,015 GB, location US, partitioned by `block_timestamp_month` (DATE), not clustered.
  - **The data ends in May 2024.** Last modified 2024-05-14; the May 2024 partition is partial (1.4 GB vs 5–7.5 GB for each full month); June 2024 onward scans 0 GB.
  - Filter relative to `CURRENT_DATE()` → 0 GB, i.e. **no rows**.
  - Filter relative to a `MAX(block_timestamp)` subquery → **1,015 GB (full scan)**. A filter computed by a subquery doesn't prune partitions.
  - Constant filter on `block_timestamp_month >= '2024-02-01'`: 20.7 GB `SELECT *`; 19.5 GB keeping whole `inputs`/`outputs`; **3.8 GB selecting only `addresses` + `value`**.
  - Latest partition from `INFORMATION_SCHEMA.PARTITIONS`: 10 MB (the minimum charge).
- **Options considered:**
  - **A. Relative to `CURRENT_DATE()`.** Pros: literal, simple, correct if the data resumed. Cons: returns 0 rows today; empty models prove nothing.
  - **B. Relative to a `MAX(block_timestamp)` subquery.** Pros: self-adjusting, no maintenance. Cons: full 1 TB scan per run, the whole monthly free tier in one run. Ruled out by cost.
  - **C. Newest partition from metadata at compile time, written into the SQL as a constant.** Pros: real data, self-adjusting, cheap, partitions pruned. Cons: a macro to write and explain; an extra 10 MB query per run; month-level granularity needs refining.
  - **D. Fixed end date in a dbt variable.** Pros: simplest, deterministic. Cons: hard-coded; manual upkeep; reads as avoiding the problem.
- **Decision:** C, with an optional `--vars` override (from D) to pin the window for reproducible runs.
- **Why (Gavin's reasoning):** It's the only option that returns real data, stays cheap, and adjusts itself if the dataset resumes updating.
- **Why not the others:** A: empty result. B: a full-table scan per run. D: manual upkeep, and doesn't really solve the problem.
- **Consequences / risks:**
  - A dbt macro (`run_query` on `bigquery-public-data.crypto_bitcoin_cash.INFORMATION_SCHEMA.PARTITIONS`, `table_name = 'transactions'`, ignoring special partition IDs like `__NULL__`) returns the newest partition date. It runs only at execution time (`execute` flag), with a safe fallback for `dbt parse`.
  - The model filters on `block_timestamp_month` with a **constant**, so partitions are pruned. A finer `block_timestamp` filter can sit on top for precision.
  - Staging should select only the columns the mart needs (column pruning: 3.8 GB vs 20 GB). To decide with the staging shape.
  - Verify after building: check the bytes billed for the model's query in the job history / `INFORMATION_SCHEMA.JOBS`.
  - Assumes the newest partition reflects the "latest data". True for an append-only blockchain table.
- **Likely interview question:** "Why not just `WHERE block_timestamp >= (SELECT MAX(...) - 3 months)`?" Key points: BigQuery only prunes partitions when the filter is known before the query runs; a filter from a subquery isn't, so it scans all 1 TB (shown by dry run). Looking up the latest partition from metadata first and writing it in as a constant gives the same result for 10 MB + ~4 GB.

## D-06: "Current balance" = net flow per address within the 3-month window, built from staging
- **Status:** accepted (2026-12-07)
- **Requirement:** B2 "Materialize a data mart table that gives the current balance for all addresses"
- **Context (checked 2026-12-07 with dry runs):**
  - Bitcoin Cash keeps no balances. Balance = Σ output value received − Σ input value spent, per address (satoshis). The dataset adds `addresses` and `value` to each input.
  - The dataset has no precomputed balances table; the `inputs`/`outputs` views are just unnested `transactions`.
  - A true all-time balance scans **147 GB per run**. The free tier is 1 TB a month, so with CI + deploy it's gone in about 5–7 runs.
  - The brief's structure (raw → 3-month staging → mart) and its note that 3 months keeps queries free both point to a mart built on staging.
- **Options considered:**
  - **A. Net flow within the window, from staging.** Pros: follows the brief's structure and cost note; costs almost nothing; coherent lineage. Cons: not a true balance; can be negative; needs honest naming.
  - **B. True all-time balance from the raw table.** Pros: semantically exact. Cons: 147 GB a run; bypasses staging; goes against the cost note.
  - **C. Incremental all-time balance (backfill + increments).** Pros: correct and cheap after backfill; the production pattern. Cons: 147 GB backfill, incremental logic, reorg handling; the frozen source makes it pointless here.
- **Decision:** A.
- **Why (Gavin's reasoning):** Consistent with the staging window and free. Together with D-07, the whole mart describes one period.
- **Why not the others:** B: cost and bypasses staging. C: the right production design, too much for a frozen source in a challenge.
- **Consequences / risks:**
  - The model description and README must say plainly: *this is the net change in balance over the staging window, not the address's true on-chain balance; values can be negative when coins received before the window are spent inside it.*
  - Naming: make the window semantics clear in the column (e.g. `net_balance_change_satoshis`) or in the column description. **Settle when building.**
  - Include window metadata (window start/end) so consumers can see the period.
  - Addresses are taken from the `addresses` array (`UNNEST`). Checked 2026-12-07 for Feb–May 2024: **0 of 24.5M outputs** have more than one address or none, so value attribution is unambiguous in this window. A dbt test asserts this stays true (if it ever fails, the attribution rule needs deciding).
  - Production answer: option C (incremental all-time balance).
- **Likely interview question:** "Is your 'current balance' actually the current balance?" Key points: no, it's the net flow over the 3-month window; it can be negative; I chose it deliberately because a true balance needs full history (147 GB a run, shown by dry run) and the brief's lineage and cost note point to the windowed reading; in production I'd build an incremental all-time balance.

## D-07: Coinbase exclusion = any address in the inputs or outputs of an `is_coinbase` transaction within the window
- **Status:** accepted (2026-12-07). Input-side assumption **verified** 2026-12-07: 0 input addresses across 15,000 coinbase transactions in the window.
- **Requirement:** B3 "excludes addresses that had at least one transaction on Coinbase"
- **Context:**
  - Coinbase transactions (`is_coinbase = true`) are the first transaction in each block and create new coins as the miner's reward. They spend no earlier outputs, so the addresses involved are expected to be the outputs' recipients (miners / pools).
  - "Coinbase the exchange" can't be identified on-chain without an external labelled address list, and the brief provides none.
  - All-history exclusion costs 62 GB (outputs only) to 115 GB (both sides) per run; from staging it's close to free.
- **Options considered:**
  - **Meaning:** (i) `is_coinbase` transactions (chosen) vs (ii) the Coinbase exchange (dismissed: not identifiable from the data).
  - **Side:** (a) outputs only: the precise meaning, slightly less work; (b) inputs **and** outputs (chosen): robust if the input side isn't empty, no extra cost from staging.
  - **Scope:** (A) within the 3-month window (chosen): free and consistent with D-06; (B) all history: exact "ever", but 62–115 GB a run and mixes time scopes.
- **Decision:** Exclude any address appearing in the inputs or outputs of any `is_coinbase = true` transaction within the staging window.
- **Why (Gavin's reasoning):** Consistent with D-06's window and free. Checking both sides guards against assumptions about coinbase inputs at no cost.
- **Why not the others:** Exchange reading: not answerable from the data. Outputs only: relies on an unchecked assumption. All history: cost, and a mart with two different time scopes.
- **Consequences / risks:**
  - A miner rewarded only *before* the window is not excluded. Documented as a known limitation.
  - Implement as an anti-join (`NOT EXISTS` / `LEFT JOIN … WHERE NULL`) against a set of coinbase addresses, not `NOT IN` (which returns no rows at all if the subquery contains a NULL).
  - Verified (2026-12-07, Feb–May 2024): 15,000 coinbase transactions, **0** input addresses. Checking inputs stays in the SQL as a cheap safeguard.
- **Likely interview question:** "What's a coinbase transaction, and how did you decide which addresses to exclude?" Key points: it's the block-reward transaction that creates new coins and has no real inputs; recipients are miners; I excluded any address on either side of one within the window; I chose the window for consistency and cost, and accepted that earlier-only miners slip through.

## D-08: Terraform structure: one root module with raw resources, files split by topic
- **Status:** accepted (2026-12-07)
- **Requirement:** A1–A4; the guideline "Do not reinvent the wheel"
- **Context:** About 15 resources (project, APIs, state bucket, 4 datasets, SA, IAM, WIF). Gavin needs to explain every resource in the review.
- **Options considered:**
  - **A. One root module, raw resources, files by topic.** Pros: every resource visible and explainable; right size. Cons: not reusable for more environments without copying.
  - **B. Own local modules.** Pros: reusable, modular. Cons: indirection and variable plumbing for code used once.
  - **C. Community modules (`terraform-google-modules/project-factory`, GitHub OIDC module).** Pros: fits "don't reinvent the wheel"; tested by others. Cons: hides what's created; many inputs; hard to account for every resource (A4); version dependencies.
- **Decision:** A.
- **Why (Gavin's reasoning):** The resources are visible and it's appropriate for this number of resources. Modular is usually better because it works at scale, but that's not needed here. Community modules make it hardest to say what gets created, because they hide the resources, which matters for A4.
- **Why not the others:** B: modularity with no reuse. C: hides resources; conflicts with being able to account for everything (A4).
- **Consequences / risks:** Files: `versions.tf`, `providers.tf`, `variables.tf`, `project.tf`, `state.tf`, `bigquery.tf`, `iam.tf`, `wif.tf`, `outputs.tf`. For more environments (dev/prod), refactor into modules or per-environment roots.
- **Likely interview question:** "The brief says don't reinvent the wheel. Why not project-factory?" Key points: at ~15 resources, raw resources are clearer and every one is accounted for (A4); community modules hide resources and add dozens of inputs; at scale I'd use modules.

## D-09: Every dataset (and the state bucket) is in the `US` multi-region
- **Status:** accepted (2026-12-07). Forced by a constraint, not chosen.
- **Requirement:** A2 (datasets); B1 / B2 (dbt reads the public data and writes to our datasets)
- **Context:** `bigquery-public-data.crypto_bitcoin_cash` is in `US` (`bq show`, 2026-12-07). A BigQuery query job runs in one location: it can't read tables in one location and write results to a dataset in another.
- **Options considered:** `US` (works); any other location, e.g. `EU` or `europe-west1` (every dbt run would fail with a location mismatch, or would need cross-region copies).
- **Decision:** `US` for all four datasets, and also for the state bucket, to keep everything in one place.
- **Why:** Forced by the data's location.
- **Consequences / risks:** In a real project with EU data-residency requirements, the source would have to be copied into the EU first (e.g. BigQuery Data Transfer Service dataset copy), or the analysis would have to stay in the US.
- **Likely interview question:** "Why are your datasets in the US when Astrafy is European?" Key points: the source data is in US, and BigQuery queries can't cross locations; data residency would need a copy step first.

## D-10: WIF accepts only tokens from the dbt repo name AND the owner's numeric GitHub ID
- **Status:** accepted (2026-12-07)
- **Requirement:** C2 (authenticate as the Terraform SA); extends D-01
- **Context:** A GitHub OIDC token carries signed claims: `repository` (a name, which can change and be reused), `repository_owner_id` and `repository_id` (permanent numbers, never reused), `ref`, `event_name`. Without an `attribute_condition`, any GitHub repo's token would be accepted by the pool.
- **Options considered:**
  - **A. Repo name only.** Pros: simplest. Cons: if the name became available (account/repo renamed or deleted), whoever registers it gets genuine tokens that pass.
  - **B. Repo name + owner's numeric ID.** Pros: closes the name-reuse hole; one extra line. Cons: one more value to maintain.
  - **C. B + restrict by branch/event.** Pros: tightest. Cons: PR refs and `main` need different rules; better done with separate SAs per workflow.
  - **D. Repo's numeric ID.** Pros: strongest single check. Cons: the repo must exist first; recreating the repo breaks auth.
- **Decision:** B. `assertion.repository == "GavinReid82/astrafy-thc-dbt" && assertion.repository_owner_id == "144469592"`; the SA binding is to `principalSet://…/attribute.repository/GavinReid82/astrafy-thc-dbt`.
- **Why (Gavin's reasoning):** It stays simple while being safe.
- **Why not the others:** A: open to name reuse. C: complexity without separate SAs. D: ordering problem and breaks if the repo is recreated.
- **Consequences / risks:**
  - The owner ID is **public** (GitHub API). The protection comes from it being **permanent and never reused**, not from secrecy. GitHub signs tokens, so claims can't be forged.
  - Renaming the account or repo breaks auth (access denied) until `github_repository` is updated and re-applied: a safe failure.
  - Next step for tighter security: separate SAs for CI (writes only `ci_*`) and deploy (writes production), each bound with a `ref` / `event_name` condition (option C).
- **Likely interview question:** "What stops another GitHub repo from using your WIF provider?" Key points: the attribute condition rejects any token whose signed claims don't match; GitHub signs them so they can't be forged; the name alone could be re-registered, so I also require the owner's permanent numeric ID.

## D-11: Setting up the project from scratch: Terraform runs as Gavin's user, with an existing project for API quota
- **Status:** accepted (2026-12-07). Records what happened during the first apply.
- **Requirement:** A1 (create the project with Terraform), A4 (nothing by hand)
- **Context:** Before any Terraform runs, *something* must have permission to create a project and link billing. Google API calls made with user credentials also need a "quota project" to count them against, and the new project doesn't exist yet.
- **What we did:**
  1. Terraform runs as Gavin through Application Default Credentials (`gcloud auth application-default login`). He can create projects and is a billing account user.
  2. During the first apply, the credentials' quota project was the existing `portfolio-evidence-rag`. It was only used to count the API calls; nothing was created in it.
  3. First apply failed: **"Cloud billing quota exceeded"**. The billing account already had 5 projects linked (the limit on new billing accounts is small). The project was created but billing wasn't linked, and Terraform marked it *tainted*.
  4. Gavin unlinked billing from 3 unused projects. `terraform untaint google_project.thc`, then re-plan: the project was **updated in place** (billing linked) instead of destroyed and recreated. Applied: 20 added, 1 changed.
  5. State migrated to `gs://astrafy-thc-gr-tfstate/terraform/state` (D-02); `plan` afterwards showed **no changes**; local state files deleted.
  6. Switched the credentials' quota project to `astrafy-thc-gr`; a separate local gcloud configuration `astrafy-thc` points at the new project.
- **Alternatives:** a dedicated bootstrap service account (needs an existing project and a key, so the same chicken-and-egg problem); an organisation landing zone with a seed project (Google's example foundation "0-bootstrap") — the right answer at scale.
- **Consequences / risks:** The very first apply always needs a human identity with project-creator and billing rights. Every later change can go through CI with a dedicated identity. The incident shows why `deletion_policy = "PREVENT"` matters: a tainted project would otherwise have been destroyed and recreated.
- **Likely interview question:** "Who ran the first apply, and with what permissions?" / "What went wrong?" Key points: my user, through ADC, because something has to exist first; billing quota failure → untaint instead of recreating → in-place update; then migrated state.

## D-12: dbt v1 (dbt-core 1.12.8 + dbt-bigquery 1.12.5), pinned exactly
- **Status:** accepted (2026-12-07)
- **Requirement:** "Data transformations with dbt-core"; C3 "Install dbt and its dependencies"
- **Context (checked 2026-12-07):** dbt's docs say a new install now gets **dbt v2** (the engine formerly called Fusion) by default; dbt v1 (dbt Core) stays fully supported but new features land only in v2. The open-source part of v2 is Apache 2.0, and the full v2 adds proprietary features under dbt's own licence. PyPI's `dbt-core` tops out at 1.12.8. An unpinned `pip install dbt-bigquery` installed **dbt-core 1.13.0b1, a beta** that nobody chose.
- **Options considered:**
  - **A. dbt v1, pinned exactly.** Pros: exactly what the brief names; Apache 2.0; mature, with stable adapters, packages and docs; pip install. Cons: older engine, no new features.
  - **B. dbt v2 (Fusion).** Pros: faster, newer, default for new projects. Cons: not "dbt-core"; partly proprietary (conflicts with the open-source theme); newer, so less proven.
  - **C. dbt v2, open-source runtime only.** Pros: newer engine, Apache 2.0. Cons: not what the brief names; less established; licensing split to explain.
- **Decision:** A. `requirements.txt` pins `dbt-core==1.12.8` and `dbt-bigquery==1.12.5`.
- **Why (Gavin's reasoning):** It's what the brief asked for, and pinning exactly avoids installing versions that may not be compatible. The unpinned install pulled in a beta.
- **Why not the others:** B / C: depart from the brief's "dbt-core" and bring licensing questions, with no benefit for two models.
- **Consequences / risks:** Upgrades become deliberate (edit the pin, run CI). Production next step: a lock file covering all dependencies (e.g. `pip-compile` / `uv lock`), since only the top-level packages are pinned here. Evaluate v2 in a real project after checking its licence and package support.
- **Likely interview question:** "Why not dbt v2?" Key points: aware of it; the brief said dbt-core; v1 is supported and fully open source; I'd evaluate v2 for a real project. "Why exact pins?" The unpinned install pulled a beta; pins make laptop and CI reproducible.

## D-13: Window = exactly 3 calendar months back from the newest transaction, plus a partition filter for pruning
- **Status:** accepted (2026-12-07). Refines D-05.
- **Requirement:** B1 "only selects the last three months of data"
- **Context (checked 2026-12-07):** newest partition `2024-05-01`, newest transaction **2024-05-13 23:57:05 UTC**. The table is partitioned on `block_timestamp_month`; a filter on `block_timestamp` alone selects the right rows but skips no partitions.
- **Options considered:**
  - **A. Whole months by partition (newest + 2 before).** Pros: simplest; pruned. Cons: ~2.4 months here; depends on where in the month the data ends.
  - **B. `block_timestamp >= max_ts − 3 months` plus `block_timestamp_month >= DATE_TRUNC(that, MONTH)`.** Pros: exactly 3 months; pruned; self-adjusting. Cons: two lookups at run time; two filters to explain.
  - **C. Last 90 days (+ partition filter).** Pros: simpler arithmetic. Cons: 90 days ≠ 3 months.
  - **D. Three most recent complete months.** Pros: clean reporting periods. Cons: drops the newest data.
- **Decision:** B. For the current data: `block_timestamp >= 2024-02-13 23:57:05` and `block_timestamp_month >= 2024-02-01`.
- **Why (Gavin's reasoning):** It gives exactly 3 months, and it moves forward if new data is added. The partition filter is what cuts the cost.
- **Why not the others:** A: not 3 months. C: approximates. D: discards the latest data.
- **Consequences / risks:**
  - Macro does two cheap lookups at run time: (1) newest `partition_id` from `INFORMATION_SCHEMA.PARTITIONS` (10 MB); (2) `MAX(block_timestamp)` within **that one partition only** (a few MB). Both results are written into the model as constants.
  - Partition filter: skips whole partitions **before** reading (cost). Timestamp filter: removes the extra rows from the first included month (accuracy).
  - The `--vars` override from D-05 pins the end timestamp for reproducible runs.
- **Likely interview question:** "Why two date filters?" Key points: the partition filter is for cost, because BigQuery skips whole months before reading, and only filters on the partition column with a constant do that; the timestamp filter is for accuracy, cutting to exactly 3 months.

## D-14: Staging keeps the source shape (one row per transaction), with only the columns the mart needs
- **Status:** accepted (2026-12-07)
- **Requirement:** B1 (staging table); B2 (the mart builds on it)
- **Context:** In the source, each row is one transaction, with `inputs` / `outputs` as nested repeated fields. The mart needs one row per address, so those lists must be unnested somewhere. dbt convention: staging mirrors its source (one row per source row, light cleanup); intermediate models reshape; marts hold the business result. BigQuery stores each column, including nested fields, separately and bills only for the columns a query reads (3.8 GB for the needed fields vs 20 GB `SELECT *`, from dry runs).
- **Options considered:**
  - **A. Source shape, only needed columns; the mart unnests.** Pros: dbt convention; ~4 GB; reusable. Cons: the mart SQL does the unnesting.
  - **B. Flatten in staging (one row per address movement).** Pros: trivial mart. Cons: staging no longer mirrors the source (really an intermediate model); not reusable at transaction level.
  - **C. All columns (`SELECT *`).** Pros: most reusable. Cons: 20 GB per run; stores unused columns.
  - **D. A + a third model `int_address_movements` (view).** Pros: textbook layering. Cons: three models where the brief asks for two.
- **Decision:** A. Columns: `transaction_hash`, `block_timestamp`, `block_timestamp_month`, `is_coinbase`, `inputs` and `outputs` reduced to `addresses` + `value`. The unnesting happens in a clearly named CTE (`address_movements`) in the mart.
- **Why (Gavin's reasoning):** It follows dbt convention and keeps it cheap: it only reads what we need.
- **Why not the others:** B: wrong layer for reshaping. C: 5× the cost for unused columns. D: an extra model the brief doesn't ask for (the growth path).
- **Consequences / risks:** Adding a new mart that needs other columns means adding them to staging (a small change, and the cost is visible). D is the refactor as the project grows.
- **Likely interview question:** "Why didn't you flatten in staging?" Key points: staging mirrors the source's grain; reshaping belongs downstream; I kept only the needed nested fields, so column storage means we read ~4 GB, not 20.

## D-15: Honest naming: the mart reports `net_balance_change_satoshis`, with the window carried in the data
- **Status:** accepted (2026-12-07). Settles the naming left open in D-06.
- **Requirement:** B2 "gives the current balance for all addresses"
- **Context:** D-06: the mart is the net flow over the 3-month window, not a true balance, and can be negative. The brief says "current balance".
- **Options considered:**
  - **A. The brief's wording (`balance_satoshis`) + a caveat in the description.** Pros: matches the brief literally. Cons: the name misdescribes the data; readers who skip the docs are misled.
  - **B. Honest names:** `net_balance_change_satoshis` / `_bch`, `received_satoshis`, `sent_satoshis`, `window_start` / `window_end`. Pros: can't be misread; the window travels with the data; received / sent make the net figure checkable. Cons: one README sentence to map it back to the brief.
  - **C. Both names.** Pros: covers both readings. Cons: two names for one number; looks indecisive.
- **Decision:** B. Model `address_balances` in `marts`.
- **Why (Gavin's reasoning):** It's clear and honest. Under A, someone who skips the docs would take the figure as an all-time balance when it only covers three months.
- **Why not the others:** A: misleading. C: confusing.
- **Consequences / risks:** The README states: *"current balance" is delivered as the net balance change over the 3-month window; see D-06 for why.* A negative value reads correctly as "spent more than received in the window" (under A it would look like broken data, because a real balance can't be negative).
- **Likely interview question:** "The brief asked for the current balance. Why isn't there a `balance` column?" Key points: a true balance needs full history (147 GB a run); the windowed figure is a net change, so I named it that; the data can't be misread.

## D-16: Workflows run `dbt build` (run + test in dependency order), in both CI and deploy
- **Status:** accepted (2026-12-07)
- **Requirement:** C4 "Run dbt run to execute the dbt models"; the requirement for "a high focus on DataOps"
- **Context:** `dbt run` builds models; `dbt test` runs tests; `dbt build` does both in dependency order (build staging → test staging → only then build the mart). The project has 8 tests (unique/not_null, one address per input/output, no coinbase addresses in the mart).
- **Options considered:**
  - **A. `dbt run` only.** Pros: literal. Cons: tests never run in CI.
  - **B. `dbt run` then `dbt test`.** Pros: literal + tests. Cons: bad staging data is built into the mart before tests catch it.
  - **C. `dbt build`.** Pros: tests are a gate (a failed staging test stops the mart); one step; dbt's recommended CI command. Cons: not the brief's literal words.
  - **D. `build` in CI, `run` in deploy.** Cons: production less protected than CI.
- **Decision:** C in both `ci.yml` and `deploy.yml`.
- **Why (Gavin's reasoning):** It does everything the brief asks for, with extra checks before the final models are touched. Under B, duplicates created in staging would be built into the mart and only then reported; under C the failing test stops the mart from being built.
- **Why not the others:** A: no tests. B: tests come too late. D: weaker protection exactly where it matters most.
- **Consequences / risks:** README states that `build` = `run` + `test`, in order. A failing test fails the PR check. Note: in deploy, a failed staging test still leaves the *new* staging table in place (dbt replaces each table as it runs); the mart keeps its previous version. Fully atomic deploys would need e.g. building to a separate dataset and swapping, or dbt's write-audit-publish pattern; out of scope.
- **Likely interview question:** "The brief said `dbt run`. Why `build`?" Key points: `build` includes `run`; it adds tests as a gate in dependency order, so bad staging data never reaches the mart.
