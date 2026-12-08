// PR 1 本ぶんのプレビュー。CI が OIDC で apply し、作るのは revision と endpoint だけ（本体・S3・IAM は ../bootstrap）。
// state は PR ごとに -backend-config="key=previews/pr-<番号>.tfstate" で分ける。
// backend の region と変数 region には同じ値を渡す。片方だけだと awscc provider が既定のリージョンを向く

terraform {
  required_version = ">= 1.12.0"
  required_providers {
    awscc = { source = "hashicorp/awscc", version = "~> 1.106" }
  }

  backend "s3" {
    // bucket / key / region は -backend-config で渡す
    use_lockfile = true
  }
}

variable "region" {
  type        = string
  description = "AWS のリージョン。bootstrap と同じ値にする（ワークフローは vars.AWS_REGION を渡す）"
  default     = "ap-northeast-1"
}

variable "function_name" {
  type        = string
  description = "bootstrap が作った web function の名前"
}

variable "exec_role_arn" {
  type        = string
  description = "bootstrap が作った実行ロール"
}

variable "pkg_bucket" {
  type        = string
  description = "zip の置き場（バージョニング有効）"
}

variable "pkg_key" {
  type        = string
  description = "この PR の zip のキー（previews/pr-<番号>/<sha>.zip）"
}

variable "pkg_version_id" {
  type        = string
  description = "zip のオブジェクトバージョン。revision はこれでコードをピン留めする"
}

variable "pr_number" {
  type = string
}

variable "git_sha" {
  type = string
}

variable "built_at" {
  type = string
}

provider "awscc" {
  region = var.region
}

// 全プロパティが Replacement なので、push ごとに新しい revision になる。endpoint が使っている revision は
// 消せない（409 ConflictException）ため、create_before_destroy で新しい方を先に作ってから古い方を消す
resource "awscc_lambda_web_function_revision" "pr" {
  function_name = var.function_name

  build_config = {
    code_config = {
      s3_object = {
        bucket     = var.pkg_bucket
        key        = var.pkg_key
        version_id = var.pkg_version_id
      }
    }
    runtime_config = {
      runtime = "nodejs24.x" // 有効値は今これだけ。Arm64 固定で、アーキテクチャを指定する属性は無い
    }
  }

  service_config = {
    execution_role_arn = var.exec_role_arn
    timeout_seconds    = 30

    // 1 環境は 2 vCPU / 2 GB 固定。プレビューの同時アクセスは数人なので低めにする
    max_concurrency_per_environment = 8

    environment_variables = {
      PREVIEW_ID = "pr-${var.pr_number}"
      PR_NUMBER  = var.pr_number
      GIT_SHA    = var.git_sha
      BUILT_AT   = var.built_at
    }
  }

  lifecycle {
    create_before_destroy = true
  }
}

// revision_weights を書かないとトラフィックが流れない
// （API の autoDeploymentMode が既定で Disabled で、CFn にも awscc にも変える属性が無い）
resource "awscc_lambda_web_function_endpoint" "pr" {
  function_name = var.function_name
  endpoint_name = "pr-${var.pr_number}"
  endpoint_type = "HomeRegion"
  auth_type     = "ApplicationManaged"
  description   = "preview for PR #${var.pr_number} (${var.git_sha})"

  revision_weights = [
    { revision_id = awscc_lambda_web_function_revision.pr.revision_id, weight = 100 },
  ]

  // app は在庫をプロセス内に持つので、環境が複数立つと状態が食い違う。それを確かめやすいよう上限を 3 にしている。
  // 立っている環境ぶんのメモリ GB 秒はアイドル中もかかる（待機中は環境が 0 まで減る）
  scaling_config  = { max_environments = 3 }
  throttle_config = { rate_limit = 100 }
}

output "preview_url" {
  // domain_name にスキームは含まれない
  value = "https://${awscc_lambda_web_function_endpoint.pr.domain_name}"
}

output "revision_id" {
  value = awscc_lambda_web_function_revision.pr.revision_id
}

output "endpoint_name" {
  value = awscc_lambda_web_function_endpoint.pr.endpoint_name
}

// 払い出しの所要時間を revision と endpoint の区間に分けるための時刻。ワークフローが差を PR コメントに出す。
// output は apply の終わりにまとめて評価されることがある。版を上げて片方の区間がほぼ 0 秒になったら、
// 区間は分かれていないので、ワークフローで revision / endpoint の状態をポーリングする形に変える
output "revision_ready_at" {
  value      = timestamp()
  depends_on = [awscc_lambda_web_function_revision.pr]
}

output "endpoint_ready_at" {
  value      = timestamp()
  depends_on = [awscc_lambda_web_function_endpoint.pr]
}
