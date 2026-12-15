terraform {
  required_version = ">= 1.3"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.30"
    }
  }
}

# Dedicated identity for the CND-ECS mitigation launcher (pipelines ecslauncherproto and
# ecslauncherprotoapprovaltest, PLATSRE-1296).
#
# Before: the launcher's step-group pod used the EKS NODE role, which carried the inline policy
# harness-poc-ecs-mitigation-launch. The nodes allow pods to reach IMDSv2 (hop limit 2), so ANY pod
# on those nodes could register task definitions, run tasks and pass harness-poc-mitigation-* roles.
#
# After: the launcher pod runs as ServiceAccount ecs-mitigation-launcher/ecs-mitigation-launcher and
# gets this role through IRSA. Only a pod using that ServiceAccount, in that namespace, can assume
# it. Once both pipelines run green on it, the inline policy is removed from the node role
# (see README.md), so other pods keep IMDS access but lose every launch permission.
#
# The hop limit stays at 2 on purpose: the Harness delegate and the K8s-template mitigations on this
# cluster still use node-role credentials (AWS connector is InheritFromDelegate).
#
# Own directory and own state. Apply as the sandbox Standard_Administrator SSO profile (the only
# principal with cluster-admin on harness-poc):
#   AWS_PROFILE=cnd-eleepierce-sandbox:Standard_Administrator terraform init && terraform plan

provider "aws" {
  region = local.region
}

locals {
  region       = "us-east-1"
  account_id   = "547641909728"
  cluster_name = "harness-poc"

  namespace       = "ecs-mitigation-launcher"
  service_account = "ecs-mitigation-launcher"

  ecs_cluster_arn = "arn:aws:ecs:${local.region}:${local.account_id}:cluster/harness-poc-mitigation"
  log_group_arn   = "arn:aws:logs:${local.region}:${local.account_id}:log-group:/ecs/harness-poc-mitigation/*"

  tags = {
    purpose  = "platsre-1296"
    owner    = "eleepierce"
    teardown = "terraform destroy in infra/ecs-launcher-identity"
  }
}

data "aws_eks_cluster" "this" {
  name = local.cluster_name
}

locals {
  oidc_issuer = trimprefix(data.aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://")
}

data "aws_iam_openid_connect_provider" "eks" {
  url = data.aws_eks_cluster.this.identity[0].oidc[0].issuer
}

provider "kubernetes" {
  host                   = data.aws_eks_cluster.this.endpoint
  cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", local.cluster_name, "--region", local.region]
  }
}

# ---------------------------------------------------------------------------------------------
# IAM role, assumable ONLY by the launcher ServiceAccount through the cluster's OIDC provider.
# ---------------------------------------------------------------------------------------------
resource "aws_iam_role" "launcher" {
  name        = "harness-poc-ecs-mitigation-launcher"
  description = "CND-ECS mitigation launcher (IRSA, ${local.namespace}/${local.service_account} on ${local.cluster_name}). PLATSRE-1296."
  tags        = local.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "LauncherServiceAccountOnly"
      Effect    = "Allow"
      Principal = { Federated = data.aws_iam_openid_connect_provider.eks.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${local.oidc_issuer}:sub" = "system:serviceaccount:${local.namespace}:${local.service_account}"
          "${local.oidc_issuer}:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })
}

# Same capabilities as the node role's harness-poc-ecs-mitigation-launch, scoped tighter where the
# API allows it. Every action here is one the launcher script actually calls (checked 2026-12-14);
# ecs:ListTasks and ecs:DescribeClusters were granted before but never used, so they are dropped.
resource "aws_iam_role_policy" "launch" {
  name = "ecs-mitigation-launch"
  role = aws_iam_role.launcher.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # These three do not support resource-level permissions.
        Sid      = "TaskDefinitions"
        Effect   = "Allow"
        Action   = ["ecs:RegisterTaskDefinition", "ecs:DeregisterTaskDefinition", "ecs:DescribeTaskDefinition"]
        Resource = "*"
      },
      {
        # Was Resource "*" with no condition. Now: only harness-poc-* task families, only on the
        # mitigation cluster.
        Sid       = "RunMitigationTasksOnMitigationClusterOnly"
        Effect    = "Allow"
        Action    = "ecs:RunTask"
        Resource  = "arn:aws:ecs:${local.region}:${local.account_id}:task-definition/harness-poc-*:*"
        Condition = { ArnEquals = { "ecs:cluster" = local.ecs_cluster_arn } }
      },
      {
        Sid      = "WatchAndStopMitigationTasks"
        Effect   = "Allow"
        Action   = ["ecs:DescribeTasks", "ecs:StopTask"]
        Resource = "arn:aws:ecs:${local.region}:${local.account_id}:task/harness-poc-mitigation/*"
      },
      {
        Sid       = "TagTasksAtRunTask"
        Effect    = "Allow"
        Action    = "ecs:TagResource"
        Resource  = "arn:aws:ecs:${local.region}:${local.account_id}:task/harness-poc-mitigation/*"
        Condition = { StringEquals = { "ecs:CreateAction" = "RunTask" } }
      },
      {
        Sid       = "PassTaskRolesToEcsOnly"
        Effect    = "Allow"
        Action    = "iam:PassRole"
        Resource  = "arn:aws:iam::${local.account_id}:role/harness-poc-mitigation-*"
        Condition = { StringEquals = { "iam:PassedToService" = "ecs-tasks.amazonaws.com" } }
      },
      {
        # Was Resource "*". Now only the mitigation log groups (and their streams).
        Sid      = "MitigationTaskLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogGroup", "logs:PutRetentionPolicy", "logs:DescribeLogStreams", "logs:GetLogEvents"]
        Resource = local.log_group_arn
      },
      {
        # Describe calls are authorised against log-group:*, so this one cannot be narrowed.
        Sid      = "FindLogGroup"
        Effect   = "Allow"
        Action   = "logs:DescribeLogGroups"
        Resource = "*"
      },
      {
        Sid    = "ForwardMitigationLogsToSpringer"
        Effect = "Allow"
        Action = ["logs:PutSubscriptionFilter", "logs:DescribeSubscriptionFilters"]
        Resource = [
          local.log_group_arn,
          "arn:aws:logs:${local.region}:006335333094:destination:cwlogs-firehose-destination-dev-twilio",
        ]
      },
      {
        Sid       = "PassSpringerDeliveryRoleToLogsOnly"
        Effect    = "Allow"
        Action    = "iam:PassRole"
        Resource  = "arn:aws:iam::${local.account_id}:role/harness-poc-cwlogs-to-springer-test"
        Condition = { StringEquals = { "iam:PassedToService" = "logs.amazonaws.com" } }
      },
      {
        # New, and needed: the Verify Image Signature step's cosign reads the image and its signature
        # through the ECR credential helper, which used to fall through to the node role's
        # AmazonEC2ContainerRegistryReadOnly. Read-only, harness-poc/* repos only.
        Sid      = "EcrAuthToken"
        Effect   = "Allow"
        Action   = "ecr:GetAuthorizationToken"
        Resource = "*"
      },
      {
        Sid      = "ReadMitigationImagesForSignatureCheck"
        Effect   = "Allow"
        Action   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:BatchCheckLayerAvailability"]
        Resource = "arn:aws:ecr:${local.region}:${local.account_id}:repository/harness-poc/*"
      },
    ]
  })
}

# ---------------------------------------------------------------------------------------------
# Namespace + ServiceAccount. A dedicated namespace, so "who can assume the launcher role" reduces
# to "who can create pods in ecs-mitigation-launcher" (cluster-admins and the Harness delegate).
# ---------------------------------------------------------------------------------------------
resource "kubernetes_namespace_v1" "launcher" {
  metadata {
    name   = local.namespace
    labels = { purpose = "platsre-1296" }
  }
}

resource "kubernetes_service_account_v1" "launcher" {
  metadata {
    name      = local.service_account
    namespace = kubernetes_namespace_v1.launcher.metadata[0].name
    annotations = {
      "eks.amazonaws.com/role-arn" = aws_iam_role.launcher.arn
    }
  }
  # The launcher never talks to the Kubernetes API.
  automount_service_account_token = false
}

output "role_arn" { value = aws_iam_role.launcher.arn }
output "namespace" { value = local.namespace }
output "service_account" { value = local.service_account }
