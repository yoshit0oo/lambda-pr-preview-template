# Lambda Web Functions PR preview template

Per-pull-request preview environments on **AWS Lambda Web Functions**, driven by GitHub Actions and Terraform.

Add the `preview:approve` label to a pull request and the app from that pull request comes up on its own HTTPS URL, which is posted back to the pull request as a comment. Push again and the preview is replaced with the new commit. Close the pull request (or remove the label) and the preview is torn down and checked for leftovers.

Your production stack can stay where it is (for example ECS). Only the previews run on Lambda Web Functions, so there is no ALB, no API Gateway and no always-on task per pull request, and idle execution environments scale down to zero.

A write-up of how this was built and measured (in Japanese): <https://zenn.dev/yoshit0oo/articles/lambda-web-functions-pr-preview>

> Code comments, pull request comments and workflow error messages in this repository are written in Japanese. Identifiers, this README and the license are in English.

## How it works

```mermaid
flowchart TD
    A["Open a pull request"] --> B["check.yml: static and test"]
    A --> C["A person adds the preview:approve label"]
    C --> D["preview.yml"]
    B -.->|both must succeed| D
    D --> E["Assume the CI role with GitHub OIDC"]
    E --> F["Zip app/ and upload it to the versioned S3 bucket"]
    F --> G["terraform apply in preview/: one revision and one endpoint"]
    G --> H["Poll /healthz until ok=true and the expected commit answers"]
    H --> I["Comment the preview URL on the pull request"]
    J["Close the pull request or remove the label"] --> K["preview-destroy.yml"]
    K --> L["terraform destroy in preview/: endpoint, then revision"]
    L --> M["Fail the job if the endpoint still exists"]
```

The same flow as text:

```
Open a pull request
  -> check.yml runs the static checks and the app tests (no AWS access)
A person adds the preview:approve label
  -> preview.yml
     -> waits until check.yml's static and test jobs both succeeded for this commit
     -> assumes the CI role with GitHub OIDC (no long-lived AWS keys)
     -> zips app/ and uploads it to the versioned S3 bucket
     -> terraform apply in preview/ (one revision + one endpoint, state per pull request)
     -> polls /healthz until it returns ok=true and the expected commit SHA
     -> comments the preview URL and timings on the pull request
Close the pull request, or remove the label
  -> preview-destroy.yml
     -> terraform destroy in preview/ (endpoint, then revision)
     -> fails the job if the endpoint is still listed
```

Right after assuming the role, both workflows mask the AWS account ID in the rest of the job log, because Terraform prints ARNs that contain it. This matters if your copy of the repository is public.

## Repository layout

| Path | What it is | Who runs it |
| --- | --- | --- |
| `app/` | The preview target: a small inventory web app (Express 5, Node.js 24). A banner at the top shows the pull request number, commit SHA, build time and execution environment ID. | - |
| `bootstrap/` | Created **once**: S3 bucket for preview Terraform state, versioned S3 bucket for zips (with a bucket policy for Lambda), a shared execution role, **the single web function**, its two log groups, the GitHub OIDC provider (or an existing one), and a least-privilege CI role that explicitly denies hourly-billed resources. State is local. | You, from your machine |
| `preview/` | One pull request's preview: **a revision and an endpoint only**. State lives in S3 at `previews/pr-<number>.tfstate`. | CI (OIDC) |
| `.github/workflows/check.yml` | Pre-merge checks. Job `static` runs `terraform fmt -check`, `terraform validate` and `actionlint`; job `test` runs `npm test` in `app/`. No AWS access. | CI, on every pull request push |
| `.github/workflows/preview.yml` | Deploys a preview for labeled pull requests. | CI |
| `.github/workflows/preview-destroy.yml` | Tears the preview down on `closed` / `unlabeled` and checks for leftovers. | CI |

The web function itself lives in `bootstrap/` because a web function can have **at most 10 endpoints** (not adjustable). Each pull request gets one endpoint on the shared function.

## Prerequisites

- An AWS account and credentials allowed to create IAM roles, an IAM OIDC provider, S3 buckets, CloudWatch log groups and Lambda Web Functions (used once, for `bootstrap/`).
- A region where Lambda Web Functions is available. Only `ap-northeast-1` (Tokyo) has been tried.
- A GitHub repository with Actions enabled, created from this template.
- Terraform `>= 1.12.0` (CI pins 1.15.7).
- AWS CLI v2 that includes the `lambda-web` commands (the workflows use the copy on the GitHub-hosted runner; locally it is only needed for the leftover checks below).
- GitHub CLI (`gh`), authenticated against your repository.
- Node.js 24, if you want to run the app or its tests locally.

## Setup

### 1. Fill in the bootstrap variables

```bash
cp bootstrap/terraform.tfvars.example bootstrap/terraform.tfvars
```

Edit `bootstrap/terraform.tfvars`. `terraform.tfvars` and `*.auto.tfvars` are ignored by git; do not commit them.

| Variable | Required | Meaning |
| --- | --- | --- |
| `repo_owner` | yes | Owner of your repository (user or organization name) |
| `repo_name` | yes | Name of your repository |
| `repo_owner_id` | yes | Numeric ID of the owner (see below) |
| `repo_id` | yes | Numeric ID of the repository (see below) |
| `region` | no | AWS region, default `ap-northeast-1` |
| `profile` | no | Named AWS CLI profile. Default `null`: the AWS provider's standard credential chain (environment variables, the default profile, and so on) is used |
| `name_prefix` | no | Prefix for physical names and the value of the `Project` tag, default `preview-lab` |
| `create_oidc_provider` | no | `true` (default) creates the GitHub OIDC provider; `false` uses the one that already exists in the account |

The numeric IDs are part of the OIDC `sub` claim for newer repositories (the immutable `repo:OWNER@OWNER-ID/REPO@REPO-ID:...` format). Get them from a clone of your repository:

```bash
gh api repos/:owner/:repo --jq .owner.id   # repo_owner_id
gh api repos/:owner/:repo --jq .id         # repo_id
```

You can also pass them as `TF_VAR_repo_owner_id` and `TF_VAR_repo_id` instead of writing them to the file.

### 2. Decide whether to create the GitHub OIDC provider

An AWS account can hold only one IAM OIDC provider for `token.actions.githubusercontent.com`. Check first:

```bash
aws iam list-open-id-connect-providers
```

- No GitHub provider listed: keep `create_oidc_provider = true`. Terraform creates it, and `terraform destroy` on `bootstrap/` deletes it again.
- A GitHub provider already exists (another project uses it): set `create_oidc_provider = false`. Terraform looks the provider up by URL and never creates or deletes it, so tearing this template down cannot break the other project's roles.

If you created the provider with this template and later start using it elsewhere, switch to `false` (or move it out of this state) **before** destroying `bootstrap/`.

### 3. Apply the bootstrap stack (once, from your machine)

This creates billable resources in your account. Review the plan before applying.

```bash
terraform -chdir=bootstrap init
terraform -chdir=bootstrap plan
terraform -chdir=bootstrap apply
```

The state for `bootstrap/` stays local (`bootstrap/terraform.tfstate`, ignored by git). Keep it: you need it to destroy the stack later. CI never touches `bootstrap/`.

### 4. Register the outputs as GitHub secrets and a variable

```bash
gh variable set AWS_REGION    --body "<the region you used for bootstrap>"
gh secret set AWS_ROLE_ARN    --body "$(terraform -chdir=bootstrap output -raw ci_role_arn)"
gh secret set EXEC_ROLE_ARN   --body "$(terraform -chdir=bootstrap output -raw exec_role_arn)"
gh secret set PKG_BUCKET      --body "$(terraform -chdir=bootstrap output -raw pkg_bucket)"
gh secret set TFSTATE_BUCKET  --body "$(terraform -chdir=bootstrap output -raw tfstate_bucket)"
gh secret set FUNCTION_NAME   --body "$(terraform -chdir=bootstrap output -raw function_name)"
```

| Name | Kind | Content | Source |
| --- | --- | --- | --- |
| `AWS_ROLE_ARN` | secret | ARN of the role CI assumes with OIDC | output `ci_role_arn` |
| `EXEC_ROLE_ARN` | secret | ARN of the execution role passed to each revision | output `exec_role_arn` |
| `PKG_BUCKET` | secret | Name of the versioned bucket that holds the zips | output `pkg_bucket` |
| `TFSTATE_BUCKET` | secret | Name of the bucket that holds the per-pull-request state | output `tfstate_bucket` |
| `FUNCTION_NAME` | secret | Name of the shared web function | output `function_name` |
| `AWS_REGION` | variable | The region used for `bootstrap/` | variable `region` |

No long-lived AWS credentials are stored in GitHub. Both preview workflows check that all six values are present and name the missing ones before calling AWS.

### 5. Create the label

```bash
gh label create preview:approve --description "Deploy a preview for this pull request (starts billing)" --color 0E8A16
```

The label is the human go signal for anything that costs money. Depending on your GitHub plan, Environments with required reviewers may not be available, so this template uses a label that works the same on every plan.

## Usage

1. Open a pull request. `check.yml` runs the jobs `static` and `test`.
2. Add the `preview:approve` label. `preview.yml` waits up to 60 seconds for both jobs to succeed on the pull request's head commit, then deploys. It does not deploy a commit that failed the checks.
3. When `/healthz` answers with `ok: true` and the expected commit SHA, the workflow comments the preview URL and the time each phase took.
4. Push more commits. Each push creates a new revision and moves the endpoint to it; the old revision is deleted afterwards.
5. Close the pull request (merged or not) or remove the label. `preview-destroy.yml` destroys the endpoint and the revision, then fails the job if the endpoint `pr-<number>` is still listed.

Notes:

- If the deploy stops at the check-waiting step, use "Re-run jobs" after `check.yml` has finished. Do not remove and re-add the label on a pull request that already has a preview: removing it tears the preview down.
- Deleting an endpoint permanently retires its domain name. Reopening a closed pull request deploys a new endpoint with a **new** URL; the URL in the earlier comment stops working.
- The endpoint uses no authentication (`auth_type = "ApplicationManaged"`). Anyone with the URL can open the preview and write to the demo inventory. Do not put real data in a preview.
- The demo inventory is kept in process memory on purpose: with up to 3 execution environments per endpoint, you can see different environments disagree. Real apps cannot keep state in process on Lambda Web Functions.

## Local development

```bash
cd app
npm ci
npm test
node index.js   # listens on port 3000, or on $PORT
```

On Lambda, the app listens on the `host:port` given in `AWS_LAMBDA_HTTP_ENDPOINT` instead. Lambda does not verify that the app is listening, which is why the deploy workflow polls `/healthz`.

## Teardown

Order matters.

1. **Close every pull request that has a preview** (or remove its label) and wait for `preview-destroy.yml` to finish. Terraform deletes the endpoint first, then the revision.
2. **Do not delete the zips in S3 by hand while revisions exist.** A revision whose S3 object is gone fails permanently, and restoring the object does not bring it back. `preview-destroy.yml` leaves the zips in place on purpose.
3. Remember that each deleted endpoint's domain name is retired for good and is never reassigned.
4. Destroy the bootstrap stack from your machine:

   ```bash
   terraform -chdir=bootstrap destroy
   ```

   Both buckets use `force_destroy`, so the zips and the preview state files are deleted with them. The two log groups are managed by `bootstrap/` and are deleted too. With `create_oidc_provider = true`, the GitHub OIDC provider is deleted as well: make sure no other role in the account uses it first (see Setup step 2).
5. Check that nothing is left:

   ```bash
   aws cloudcontrol list-resources --type-name AWS::Lambda::WebFunction
   ```

6. Delete the GitHub secrets and the `AWS_REGION` variable, which now point at deleted resources.

If Lambda created the log groups before `bootstrap/` declared them (for example, a preview ran after an earlier destroy), `apply` fails with "already exists". Import them first with `terraform import`.

## Constraints

- **10 endpoints per web function**, not adjustable. That is at most 10 live previews at a time. The deploy comment warns when 8 or more are in use. For more, you would need one web function per pull request, which this template does not do.
- **Node.js 24 only.** `nodejs24.x` is the only runtime value available, packaged as a zip (Arm64). Container images are not supported, and HTTP/1.1 only: WebSocket upgrades are stripped.
- **The `awscc` provider support is new.** `hashicorp/aws` does not support Lambda Web Functions yet; this template uses `hashicorp/awscc`. Nested settings are attributes, not blocks, and `awscc` cannot detect drift on these resources.
- **You pay for what runs in your account.** Memory GB-seconds are billed while execution environments exist, including idle time before they scale down. Set up an AWS Budgets alert for the account before you start.

## Known limitations

- These changes have **not been tried against real AWS** yet; they were checked with `terraform validate` and `actionlint` only:
  - `profile` defaulting to `null` (authentication through the standard credential chain).
  - The CI role's trust policy narrowed to the `pull_request` event (both `sub` formats end in `:pull_request` instead of `:*`).
  - `create_oidc_provider = false` (using an existing OIDC provider).
  - Passing `vars.AWS_REGION` to `preview/` as `region`, so that the backend, the S3 calls and the `awscc` provider all use the same region.
- **Pull requests from forks** are expected to stop at the "settings present" check, because GitHub does not pass repository secrets or OIDC tokens to workflows triggered by pull requests from forks. This has not been tested.
- **Lock file hashes cover two platforms only** (`linux_amd64` and `windows_amd64`). On another platform (for example macOS), `terraform init -lockfile=readonly` may fail; run `terraform providers lock` for your platform in your own copy.
- **Only `ap-northeast-1` (Tokyo) has been tried.**
- The IAM action names granted to the CI role for Lambda Web Functions were inferred from naming patterns, not taken from the Service Authorization Reference. Deploy, redeploy, endpoint listing and teardown worked with them. If you add operations and get `AccessDenied`, add the action name from the error message (see the comment in `bootstrap/main.tf`).
- The format of the Cloud Control identifier for `AWS::Lambda::WebFunctionEndpoint`, used by the second leftover check in `preview-destroy.yml`, has not been confirmed.
- Whether an idle preview costs nothing at all has not been measured.

## License

[MIT](LICENSE)
