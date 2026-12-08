// 手元から 1 回だけ apply する土台。PR ごとに作るのは revision と endpoint だけ（../preview）。
// web function 本体をここで作るのは、endpoint が 1 つの web function に 10 本までだから。
// state はローカルに置き、CI には触らせない（CI のロールにはこの土台を変える権限が無い）。

terraform {
  required_version = ">= 1.12.0"
  required_providers {
    aws   = { source = "hashicorp/aws", version = "~> 6.0" }
    awscc = { source = "hashicorp/awscc", version = "~> 1.106" }
    // 宣言しなくても動くが、版を .terraform.lock.hcl で固定するために書く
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

variable "repo_owner" {
  type        = string
  description = "プレビューを払い出す GitHub リポジトリの所有者（ユーザー名または Organization 名）"
}

variable "repo_name" {
  type        = string
  description = "プレビューを払い出す GitHub リポジトリの名前"
}

// 数値 ID は既定値を置かない。リポジトリを作り直すと ID が変わり、AssumeRole が原因の見えない形で落ちるため
variable "repo_owner_id" {
  type        = number
  description = "GitHub のリポジトリ所有者の数値 ID。gh api repos/:owner/:repo --jq .owner.id で取る（TF_VAR_repo_owner_id で渡す）"
}

variable "repo_id" {
  type        = number
  description = "GitHub のリポジトリの数値 ID。gh api repos/:owner/:repo --jq .id で取る（TF_VAR_repo_id で渡す）"
}

// OIDC プロバイダは 1 アカウントに同じ URL で 1 つしか作れない。既にあるなら false にする（作らず、destroy でも消さない）。
// true で作ったものを destroy すると、このプロバイダを使うほかのロールも AssumeRole できなくなる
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

// zip の置き場。Web Functions はコードを S3 からしか受け取らない

resource "aws_s3_bucket" "pkg" {
  bucket        = "${var.name_prefix}-pkg-${random_id.suffix.hex}"
  force_destroy = true
}

resource "aws_s3_bucket_versioning" "pkg" {
  // revision は versionId でコードを固定するので、バージョニングは必須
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

// Lambda は revision の作成時にこのポリシーを確認し、無ければ作成を拒否する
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

// web function 本体は入れ物で、設定できるのは名前とタグだけ

resource "awscc_lambda_web_function" "app" {
  function_name = "${var.name_prefix}-${random_id.suffix.hex}"

  // awscc は aws provider の default_tags を受け取らないので、同じタグをここにも書く
  tags = [
    { key = "Project", value = var.name_prefix },
  ]
}

// Web Functions が自動で作るロググループは state に入らず保持も無期限なので、先に宣言して 7 日にする。
// 払い出しが先に走って自動で作られていると apply が「既に存在する」で失敗する。その場合は先に terraform import する
resource "aws_cloudwatch_log_group" "app" {
  name              = "/aws/lambda/web/${awscc_lambda_web_function.app.function_name}"
  retention_in_days = 7
}

resource "aws_cloudwatch_log_group" "app_local" {
  name              = "/aws/lambda/web/${awscc_lambda_web_function.app.function_name}.local"
  retention_in_days = 7
}

// thumbprint_list は書かない。不要なうえ、`[]` と書くと作成後の plan に差分が出ることがある
resource "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 1 : 0

  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

// create_oidc_provider = false のときは既存のプロバイダを URL で引く。無ければ plan で失敗する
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
  // description は ASCII / Latin-1 しか通らない。日本語にすると CreateRole が ValidationError で落ちる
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
          // sub は 2026-07-15 以降に作ったリポジトリだと ID 入りの immutable 形式、それより前は旧形式なので両方許す。
          // 末尾を :* にするとどのブランチのどのワークフローからでも引き受けられるので、pull_request に絞る。
          // push など別のイベントで使うワークフローを足すときは、ここにも足す
          "token.actions.githubusercontent.com:sub" = [
            "repo:${var.repo_owner}@${var.repo_owner_id}/${var.repo_name}@${var.repo_id}:pull_request",
            "repo:${var.repo_owner}/${var.repo_name}:pull_request",
          ]
        }
      }
    }]
  })
}

// WebFunctionsOnThisFunctionOnly のアクション名（lambda: の接頭辞を含む）は公式の一覧で確かめておらず、命名規則から推したもの。
// AccessDenied が出たら、メッセージに出た名前だけを足して bootstrap を apply し直す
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
        // 時間課金のリソース作成と、CI ロールが自分の権限を広げる操作（ロール作成・ポリシー付与）を拒否する。
        // Allow を将来広げても、ここに挙げた操作には届かない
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
  value = [
    aws_cloudwatch_log_group.app.name,
    aws_cloudwatch_log_group.app_local.name,
  ]
}
