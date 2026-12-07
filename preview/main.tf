// PR 1 本ぶんのプレビュー。CI（GitHub Actions）から OIDC で apply する。
//
// ここで作るのは revision と endpoint の 2 つだけ。web function 本体・S3・IAM は
// ../bootstrap が 1 回だけ作ったものを使う（endpoint は 1 つの web function に 10 本まで）。
//
// state は PR ごとに別ファイルへ分ける:
//   terraform init -backend-config="bucket=<tfstate バケット>" \
//                  -backend-config="key=previews/pr-<番号>.tfstate" \
//                  -backend-config="region=<リージョン>"
// ワークフローは backend の region と変数 region の両方に GitHub の variable AWS_REGION を渡す。
// 片方だけだと、state は選んだリージョンに置かれるのに awscc provider だけが既定のリージョンを向く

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

// コードのスナップショット。全プロパティが Replacement なので、push ごとに新しい revision になる。
// 置き換えは create_before_destroy にする。Terraform の既定（古い方を消してから新しい方を作る）だと、
// 同じ PR に 2 回目の push をしたときに endpoint がまだ参照している revision を消しにいき、
// Lambda Web が DeleteWebFunctionRevision を 409 ConflictException（endpoint が使っている revision は
// 消せない）で拒否する。
// 先に作ると「新しい revision を作る → endpoint の revision_weights を新しい方へ更新 → 古い方を消す」の順になり、
// 409 は出ない。
// この構成は revision に名前を付けておらず revision_id は払い出し側が決めるので、新旧が同時に存在しても名前は衝突しない。
// 片付け（destroy）は endpoint → revision の順のままで、この設定の影響を受けない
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
      runtime = "nodejs24.x" // 現在の有効値はこれだけ。Arm64 固定で指定する属性は無い
    }
  }

  service_config = {
    execution_role_arn = var.exec_role_arn
    timeout_seconds    = 30

    // プレビューは同時アクセスが数人なので天井は低くしておく（1 環境 = 2 vCPU / 2 GB 固定）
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

// この PR 専用の HTTPS 口。revision_weights を書かないとトラフィックが流れない
// （API の autoDeploymentMode の既定が Disabled で、CFn にも awscc にもその属性が無い）
resource "awscc_lambda_web_function_endpoint" "pr" {
  function_name = var.function_name
  endpoint_name = "pr-${var.pr_number}"
  endpoint_type = "HomeRegion"
  auth_type     = "ApplicationManaged"
  description   = "preview for PR #${var.pr_number} (${var.git_sha})"

  revision_weights = [
    { revision_id = awscc_lambda_web_function_revision.pr.revision_id, weight = 100 },
  ]

  // 環境数の上限は 3。app は在庫をプロセス内に持つので、実行環境が複数立つと状態が食い違う。
  // その食い違いを画面で確かめやすいように 2 ではなく 3 にしている（2 だと 2 つ目が立つかどうかが運に左右される）。
  // 代償は、立っている環境ぶんのメモリ GB 秒（アイドル中も乗る）。待機中は 0 まで落ちる。
  // レートはプレビューなので小さいまま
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

// ---- 払い出しの区間計測 ----
//
// 払い出しの所要時間を「revision ができるまで」と「endpoint ができるまで」に分けるための時刻。
// apply は 1 回のまま、ワークフロー側が apply 開始時刻とこの 2 つの差を計算して PR コメントに出す。
// -target で apply を 2 段に分ける案は、plan の全体性が崩れ、片付け（destroy は 1 回）と
// 経路が非対称になるので採らなかった。
//
// この方式には壊れ方がある。timestamp() は apply 時に評価されるが、ルートモジュールの output は
// リソース作成の直後ではなく apply の終わり側でまとめて評価されうる。そうなると 2 つが実質同じ時刻になり、
// 区間は分かれて見えない（片方が apply 全体、もう片方がほぼ 0 秒になる）。PR コメントの数字で次のように判定する:
//   - endpoint の区間が 2 秒を下回る、または片方がほぼ 0 で和が apply 全体とほぼ一致する → 機能していない
//   - 2 区間とも 2 秒以上で、和が apply 全体より小さい → 機能している
// 作者の環境（ワークフローと .terraform.lock.hcl が固定する Terraform と provider の版）で払い出したときは、
// 2 区間とも 10 秒を超え、和は apply 全体より小さかった（機能している）。秒数はリージョンや混み具合で変わりうる目安。
// Terraform や provider の版を上げて「機能していない」に当たる数字が出たら、ワークフローが
// revision / endpoint の状態をポーリングして Active を検出する形に変える。
// revision と endpoint は API 側の作成時刻 created_at も持っている。こちらで代えられるかは確かめていない
output "revision_ready_at" {
  value      = timestamp()
  depends_on = [awscc_lambda_web_function_revision.pr]
}

output "endpoint_ready_at" {
  value      = timestamp()
  depends_on = [awscc_lambda_web_function_endpoint.pr]
}
