// 1 回だけ手元から apply する土台。
//
// ここで作るもの: プレビュー用スタックの Terraform state を置く S3 バケット /
// zip の置き場（バージョニング + Lambda サービスプリンシパルへのバケットポリシー）/
// 共有の実行ロール / web function 本体 1 つ / GitHub Actions の OIDC プロバイダ（既存のものも使える）/
// CI が AssumeRole する権限最小のロール。
//
// PR ごとに払い出すのは revision と endpoint だけ（../preview）。
// 本体をここで 1 回作るのは、endpoint が「1 つの web function に 10 本まで」だから。
//
// apply は人が手元から行う。課金の起点になるリソースを作るので、plan の中身を確かめてから実行する。
// state はローカルに置く（土台は CI から触らせない。CI のロールにはこの土台を変える権限が無い）。
// 必須の変数は terraform.tfvars.example を写して埋める。

terraform {
  required_version = ">= 1.12.0"
  required_providers {
    aws   = { source = "hashicorp/aws", version = "~> 6.0" }
    awscc = { source = "hashicorp/awscc", version = "~> 1.106" }
    // random_id.suffix が使う。宣言しなくても公式 provider が暗黙に解決されて動くが、
    // それだと版が実行日に依存する。版は .terraform.lock.hcl と合わせて固定する
    random = { source = "hashicorp/random", version = "~> 3.9" }
  }
}

variable "region" {
  type        = string
  description = "AWS のリージョン。Lambda Web Functions が使えるリージョンにする。GitHub の variable AWS_REGION にも同じ値を入れる"
  default     = "ap-northeast-1"
}

variable "profile" {
  type        = string
  description = "AWS CLI の名前付き profile。null（既定）なら AWS provider の標準の探し方（環境変数・既定の profile など）に任せる"
  default     = null
}

variable "name_prefix" {
  type        = string
  description = "AWS 上の物理名の接頭辞。タグ Project の値にも使う"
  default     = "preview-lab"
}

// GitHub の OIDC トークンの sub を組むのに要る 4 つ。
// 2026-07-15 以降に作った GitHub リポジトリは、sub が repo:OWNER@OWNER-ID/REPO@REPO-ID:... の immutable 形式になる。
// それより前のリポジトリは旧形式 repo:OWNER/REPO:... のまま。信頼ポリシーは両方を許す（下の aws_iam_role.ci）。
// 自分のリポジトリがどちらかは、preview.yml の「OIDC トークンの sub を確認する」step の出力で確かめられる。
variable "repo_owner" {
  type        = string
  description = "プレビューを払い出す GitHub リポジトリの所有者（ユーザー名または Organization 名）"
}

variable "repo_name" {
  type        = string
  description = "プレビューを払い出す GitHub リポジトリの名前"
}

// 数値 ID は default を持たせず必須にする。default に直書きすると、リポジトリを作り直したときに
// 信頼ポリシーが黙って合わなくなり、AssumeRole が原因の分かりにくい形で落ちる。
// 値を渡さなければ apply の入口で止まるので、壊れ方が「黙って」から「明示的に」に変わる。
variable "repo_owner_id" {
  type        = number
  description = "GitHub のリポジトリ所有者の数値 ID。gh api repos/:owner/:repo --jq .owner.id で取る（TF_VAR_repo_owner_id で渡す）"
}

variable "repo_id" {
  type        = number
  description = "GitHub のリポジトリの数値 ID。gh api repos/:owner/:repo --jq .id で取る（TF_VAR_repo_id で渡す）"
}

// GitHub Actions の OIDC プロバイダは、1 つの AWS アカウントに同じ URL で 1 つしか作れない。
// すでに別の用途で作ってあるアカウントでは、新しく作ろうとすると apply が「既に存在する」で失敗する。
// その場合は false にして既存のものを使う。false のときはプロバイダを作らず、destroy でも消さない。
// true のまま destroy すると、このプロバイダを使っているほかのロールも AssumeRole できなくなる
variable "create_oidc_provider" {
  type        = bool
  description = "GitHub Actions の OIDC プロバイダを新しく作るなら true。アカウントにすでにあるものを使うなら false"
  default     = true
}

provider "aws" {
  region  = var.region
  profile = var.profile

  default_tags {
    tags = {
      Project = var.name_prefix
    }
  }
}

provider "awscc" {
  region  = var.region
  profile = var.profile
}

data "aws_caller_identity" "me" {}

resource "random_id" "suffix" {
  byte_length = 4
}

// ---- プレビュー用スタックの state 置き場 ----

resource "aws_s3_bucket" "tfstate" {
  bucket        = "${var.name_prefix}-tfstate-${random_id.suffix.hex}"
  force_destroy = true
}

resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

// ---- zip の置き場。Web Functions はコードを S3 からしか受け取らない ----

resource "aws_s3_bucket" "pkg" {
  bucket        = "${var.name_prefix}-pkg-${random_id.suffix.hex}"
  force_destroy = true
}

resource "aws_s3_bucket_versioning" "pkg" {
  // バージョニングは必須（revision は versionId でコードをピン留めする）
  bucket = aws_s3_bucket.pkg.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "pkg" {
  bucket                  = aws_s3_bucket.pkg.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

// Lambda は revision 作成時にこのポリシーを検査し、無ければリクエストを拒否する
resource "aws_s3_bucket_policy" "pkg" {
  bucket = aws_s3_bucket.pkg.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "AllowLambdaWebFunctionsRead"
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = ["s3:GetObject", "s3:GetObjectVersion"]
      Resource  = "${aws_s3_bucket.pkg.arn}/*"
      Condition = {
        StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.me.account_id }
        ArnLike = {
          "aws:SourceArn" = "arn:aws:lambda:${var.region}:${data.aws_caller_identity.me.account_id}:web-function/${awscc_lambda_web_function.app.function_name}/revision/*"
        }
      }
    }]
  })
}

// ---- 実行ロール（プレビュー間で共用）----

resource "aws_iam_role" "exec" {
  name = "${var.name_prefix}-exec-${random_id.suffix.hex}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "exec_basic" {
  role       = aws_iam_role.exec.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

// ---- web function 本体（入れ物。設定できるのは名前とタグだけ）----

resource "awscc_lambda_web_function" "app" {
  function_name = "${var.name_prefix}-${random_id.suffix.hex}"

  // awscc は aws provider の default_tags を受け取らないので、同じタグをここにも書く
  tags = [
    { key = "Project", value = var.name_prefix },
  ]
}

// ---- ロググループ 2 本（本体の名前から決まる）----

// Web Functions はこの 2 本を自動で作るが、自動で作られたものは state に入らず、保持期間も無期限になる。
// 名前は function_name から決定的に導けるので、先に宣言して Terraform の管理下に置き、保持を 7 日にする。
// こうすると bootstrap の destroy でロググループも一緒に消え、片付けの手作業が 1 つ減る。
//
// 注意: 自動作成が先に起きた環境（この宣言より先に払い出しが走った環境）では、
// apply が「既に存在する」で失敗する。その場合は apply の前に terraform import で取り込む。
// 作り直すときも同じで、destroy のあとに払い出しが走ってロググループが自動で作り直されていたら import が先
resource "aws_cloudwatch_log_group" "app" {
  name              = "/aws/lambda/web/${awscc_lambda_web_function.app.function_name}"
  retention_in_days = 7
}

resource "aws_cloudwatch_log_group" "app_local" {
  name              = "/aws/lambda/web/${awscc_lambda_web_function.app.function_name}.local"
  retention_in_days = 7
}

// ---- GitHub Actions の OIDC ----

// thumbprint は要らない（指定しても無視される）。IAM が信頼済み CA で JWKS の TLS を検証する。
// thumbprint_list は属性ごと書かない。`[]` を書くと、作成後の plan に thumbprint_list の要素を消す
// in-place 変更が出ることがある（作成時に AWS 側が値を埋めるためと見られる）
resource "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 1 : 0

  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

// create_oidc_provider = false のときは、アカウントにすでにあるプロバイダを URL で引く。
// 見つからなければ plan の時点で失敗するので、その場合は true にして新しく作る
data "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 0 : 1

  url = "https://token.actions.githubusercontent.com"
}

locals {
  github_oidc_provider_arn = (
    var.create_oidc_provider
    ? aws_iam_openid_connect_provider.github[0].arn
    : data.aws_iam_openid_connect_provider.github[0].arn
  )
}

resource "aws_iam_role" "ci" {
  // 下の description は IAM が ASCII / Latin-1 しか受け付けず、日本語だと CreateRole が
  // ValidationError で落ちる。AWS に送る値は英語にする
  name        = "${var.name_prefix}-ci-${random_id.suffix.hex}"
  description = "Assumed by GitHub Actions via OIDC. Can touch only preview revisions and endpoints."

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.github_oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        }
        StringLike = {
          // immutable 形式と旧形式の両方を許す。どちらの形式になるかはリポジトリの作成日で決まる（上の変数のコメント）。
          // 末尾は pull_request イベントに絞る。このロールを使うのは preview.yml と preview-destroy.yml だけで、
          // どちらも on: pull_request で動く。末尾を :* にすると、同じリポジトリのどのブランチの
          // どのワークフローからでもこのロールを引き受けられてしまう。
          // ほかのイベント（push・workflow_dispatch など）から使うワークフローを足すときは、ここにも足す
          "token.actions.githubusercontent.com:sub" = [
            "repo:${var.repo_owner}@${var.repo_owner_id}/${var.repo_name}@${var.repo_id}:pull_request",
            "repo:${var.repo_owner}/${var.repo_name}:pull_request",
          ]
        }
      }
    }]
  })
}

// CI に渡す権限。プレビューの払い出しと片付けに要るものだけ。
//
// WebFunctionsOnThisFunctionOnly のアクション名は、一次ソース（Service Authorization Reference）で
// 確かめたものではない。revision と endpoint の操作を名前の規則から推した 8 つで、
// サービスプレフィックス lambda: も同じく推測である。作者の環境では、払い出し・push による差し替え・
// endpoint の一覧・片付けが、この 8 つで AccessDenied が出ずに通った。
// 間違っていても権限が広がる向きにはならず、AccessDenied として表に出る。
//
// 操作を足して AccessDenied が出たときの手順:
//   1. エラーメッセージに出たアクション名を 1 つだけこのリストに足し、bootstrap を apply する
//   2. 払い出しまたは片付けをやり直す。通るまで 1 と 2 を繰り返す
// 足す根拠は AccessDenied のメッセージだけにする。推測で先回りして足すと、
// どの名前が本当に要ったのかが分からなくなる。
resource "aws_iam_role_policy" "ci" {
  name = "preview-deploy"
  role = aws_iam_role.ci.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "CloudControlForAwsccProvider"
        Effect = "Allow"
        Action = [
          "cloudformation:CreateResource",
          "cloudformation:GetResource",
          "cloudformation:UpdateResource",
          "cloudformation:DeleteResource",
          "cloudformation:ListResources",
          "cloudformation:GetResourceRequestStatus",
        ]
        Resource = "*"
      },
      {
        Sid    = "WebFunctionsOnThisFunctionOnly"
        Effect = "Allow"
        Action = [
          "lambda:CreateWebFunctionRevision",
          "lambda:GetWebFunctionRevision",
          "lambda:DeleteWebFunctionRevision",
          "lambda:CreateWebFunctionEndpoint",
          "lambda:GetWebFunctionEndpoint",
          "lambda:UpdateWebFunctionEndpoint",
          "lambda:DeleteWebFunctionEndpoint",
          "lambda:ListWebFunctionEndpoints",
        ]
        Resource = [
          "arn:aws:lambda:${var.region}:${data.aws_caller_identity.me.account_id}:web-function/${awscc_lambda_web_function.app.function_name}",
          "arn:aws:lambda:${var.region}:${data.aws_caller_identity.me.account_id}:web-function/${awscc_lambda_web_function.app.function_name}/*",
        ]
      },
      {
        Sid      = "ReadOnlyLookups"
        Effect   = "Allow"
        Action   = ["lambda:GetWebAccountSettings", "lambda:ListWebFunctions", "sts:GetCallerIdentity"]
        Resource = "*"
      },
      {
        Sid      = "PassExecutionRoleToLambdaOnly"
        Effect   = "Allow"
        Action   = ["iam:PassRole"]
        Resource = aws_iam_role.exec.arn
        Condition = {
          StringEquals = { "iam:PassedToService" = "lambda.amazonaws.com" }
        }
      },
      {
        Sid      = "PutPreviewPackages"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:GetObject", "s3:GetObjectVersion", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.pkg.arn}/previews/*"
      },
      {
        Sid      = "ListPackageBucket"
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:GetBucketVersioning"]
        Resource = aws_s3_bucket.pkg.arn
      },
      {
        Sid      = "TerraformState"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.tfstate.arn, "${aws_s3_bucket.tfstate.arn}/*"]
      },
      {
        // 時間課金のリソースは CI からは作らせない。プレビューの払い出しに要らないものを明示的に拒否し、
        // CI ロールが自分の権限を広げる操作（ロールの作成とポリシーの付与）も拒否する。
        // Allow の範囲を将来うっかり広げても、ここに挙げた操作には届かない
        Sid    = "DenyBillableInfra"
        Effect = "Deny"
        Action = [
          "ec2:RunInstances",
          "ec2:AllocateAddress",
          "ec2:CreateNatGateway",
          "ec2:CreateVpcEndpoint",
          "rds:*",
          "elasticloadbalancing:*",
          "eks:*",
          "elasticache:*",
          "es:*",
          "opensearch:*",
          "sagemaker:*",
          "redshift:*",
          "ecs:CreateCluster",
          "ecs:CreateService",
          "ecs:RunTask",
          "lambda:CreateFunction",
          "iam:CreateRole",
          "iam:AttachRolePolicy",
          "iam:PutRolePolicy",
        ]
        Resource = "*"
      },
    ]
  })
}

output "ci_role_arn" {
  value = aws_iam_role.ci.arn
}

output "exec_role_arn" {
  value = aws_iam_role.exec.arn
}

output "function_name" {
  value = awscc_lambda_web_function.app.function_name
}

output "pkg_bucket" {
  value = aws_s3_bucket.pkg.id
}

output "tfstate_bucket" {
  value = aws_s3_bucket.tfstate.id
}

output "log_group_names" {
  // 宣言したロググループ 2 本。Terraform 管理下なので bootstrap の destroy で消える
  value = [
    aws_cloudwatch_log_group.app.name,
    aws_cloudwatch_log_group.app_local.name,
  ]
}
