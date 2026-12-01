terraform {
  required_version = ">= 1.3"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

# Disposable test for PLATSRE-2349: can a Harness pipeline run a command ON an EC2 host?
# Path under test: Harness -> ECS launcher (ecslauncherproto) -> Fargate task running the
# signed ec2-ssm-run image under its own task role -> ssm:SendCommand -> SSM Agent on the
# instance runs the command -> the task polls GetCommandInvocation and prints the output.
#
# Own directory and own state, so `terraform destroy` here removes only this.
#
#   cd infra/ec2-ssm-harness-test && terraform init && terraform apply
#   ... run the pipeline ...
#   terraform destroy

locals {
  vpc_id          = "vpc-03e74700845a3fd3e"
  subnet_id       = "subnet-0a53a43b9278b1b7b"
  name            = "harness-poc-ec2-ssm-target"
  mitigation_name = "ec2-ssm-run"
  # The platform:role tag the narrow SendCommand grant keys on (see aws_iam_role.sendcommand).
  target_platform_role = "ec2-ssm-harness-test"
  # Cross-account test (PLATSRE-2349): the same narrow role, created through Admiral (cloud
  # resource 1MTgxNjk) in the real ABBA dev account platform-dev-twilio. Admiral owns it, not
  # this state; its trust names our task role with the same ec2ssm-* session-name condition.
  abba_sendcommand_role_arn = "arn:aws:iam::006335333094:role/harness-poc-ec2-ssm-sendcommand"
  tags = {
    purpose  = "platsre-2349"
    owner    = "eleepierce"
    teardown = "terraform destroy in infra/ec2-ssm-harness-test"
  }
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# No ingress at all. Egress 443 only, which is all SSM Agent needs (via the NAT gateway).
resource "aws_security_group" "target" {
  name        = "${local.name}-sg"
  description = "ec2-ssm test target: no ingress, egress 443 for SSM Agent"
  vpc_id      = local.vpc_id
  tags        = local.tags

  egress {
    description = "SSM Agent to the SSM endpoints"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# Instance role: only what SSM Agent needs to register and take commands.
resource "aws_iam_role" "instance" {
  name = "${local.name}-instance"
  tags = local.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "instance_ssm" {
  role       = aws_iam_role.instance.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Lets the host pull the signed admin-verifier and mitigation images from the OTK ECR (the
# twilio-ec2-run-docker-image document's backup registry), which shares them with the org.
resource "aws_iam_role_policy_attachment" "instance_ecr" {
  role       = aws_iam_role.instance.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

resource "aws_iam_instance_profile" "instance" {
  name = "${local.name}-instance"
  role = aws_iam_role.instance.name
  tags = local.tags
}

resource "aws_instance" "target" {
  ami                    = data.aws_ssm_parameter.al2023_ami.value
  instance_type          = "t3.micro"
  subnet_id              = local.subnet_id
  vpc_security_group_ids = [aws_security_group.target.id]
  iam_instance_profile   = aws_iam_instance_profile.instance.name

  metadata_options {
    http_tokens = "required"
  }

  # Make it look like a host the real twilio-ec2-run-docker-image document expects: Docker,
  # ENVIRONMENT/ROLES in /etc/environment, and registry credentials in root's docker config.
  user_data                   = file("${path.module}/user-data.sh")
  user_data_replace_on_change = true

  tags = merge(local.tags, { Name = local.name, "platform:role" = local.target_platform_role })
}

# Negative-test host: identical network/profile, but NO platform:role tag. The narrow grant
# must refuse SendCommand to it. It never needs to run anything, so no user-data.
resource "aws_instance" "untagged" {
  ami                    = data.aws_ssm_parameter.al2023_ami.value
  instance_type          = "t3.micro"
  subnet_id              = local.subnet_id
  vpc_security_group_ids = [aws_security_group.target.id]
  iam_instance_profile   = aws_iam_instance_profile.instance.name

  metadata_options {
    http_tokens = "required"
  }

  tags = merge(local.tags, { Name = "${local.name}-untagged" })
}

# A byte-for-byte copy of the real document's Content (see the header of the yaml file),
# under the real name, because the StackSet that deploys it does not target sandbox accounts.
resource "aws_ssm_document" "run_docker_image" {
  name            = "twilio-ec2-run-docker-image"
  document_type   = "Command"
  document_format = "YAML"
  content         = file("${path.module}/ssm-doc/twilio-ec2-run-docker-image.yaml")
  tags            = merge(local.tags, { "twilio-shared" = "true", "cnf.twilio.com/access-level" = "operate" })
}

# ECR repo the launcher derives from the mitigation name: harness-poc/<name>.
resource "aws_ecr_repository" "mitigation" {
  name                 = "harness-poc/${local.mitigation_name}"
  image_tag_mutability = "MUTABLE"
  force_delete         = true
  tags                 = local.tags
}

# Task role the launcher derives from the mitigation name: harness-poc-mitigation-<name>.
# One narrow policy: send the vetted twilio-ec2-run-docker-image document (and nothing else,
# not even AWS-RunShellScript) to exactly this instance, and read the result.
resource "aws_iam_role" "task" {
  name = "harness-poc-mitigation-${local.mitigation_name}"
  tags = local.tags

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ecs-tasks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# The task role itself can do exactly one thing: assume the SendCommand role below. This is the
# shape a real ABBA run would have, where that role lives in the host's account. (Test A:
# same account, so it proves the policy and the assume-role path, not anything cross-account.)
resource "aws_iam_role_policy" "task" {
  name = "assume-sendcommand-role-only"
  role = aws_iam_role.task.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid      = "AssumeSendCommandRoleOnly"
      Effect   = "Allow"
      Action   = ["sts:AssumeRole"]
      Resource = [aws_iam_role.sendcommand.arn, local.abba_sendcommand_role_arn]
    }]
  })
}

# The narrow grant under test: SendCommand for ONE named document, only to instances carrying
# a given platform:role tag. No shell document, no sessions. Modelled on the Admiral templates
# ssm-cross-account (documents) and ssm_role_based_remote_access (tagged instances), split so
# the tag condition applies only to the instance statement.
resource "aws_iam_role" "sendcommand" {
  name = "harness-poc-ec2-ssm-sendcommand"
  tags = local.tags

  # Trust: only the task role, and only with a session name that starts "ec2ssm-". The runner
  # builds that name from the ECS task ID, which links CloudTrail back to the Harness run
  # (the launcher sets the task's startedBy and harness_execution tag).
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = aws_iam_role.task.arn }
      Action    = "sts:AssumeRole"
      Condition = { StringLike = { "sts:RoleSessionName" = "ec2ssm-*" } }
    }]
  })
}

resource "aws_iam_role_policy" "sendcommand" {
  name = "narrow-sendcommand"
  role = aws_iam_role.sendcommand.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "SendOnlyVettedDocuments"
        Effect   = "Allow"
        Action   = ["ssm:SendCommand"]
        Resource = [aws_ssm_document.run_docker_image.arn]
      },
      {
        Sid      = "OnlyToTaggedInstances"
        Effect   = "Allow"
        Action   = ["ssm:SendCommand"]
        Resource = ["arn:aws:ec2:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:instance/*"]
        Condition = {
          StringLike = { "ssm:resourceTag/platform:role" = [local.target_platform_role] }
        }
      },
      {
        # Read-only. GetCommandInvocation does not support resource-level permissions.
        Sid      = "ReadResult"
        Effect   = "Allow"
        Action   = ["ssm:GetCommandInvocation", "ssm:ListCommandInvocations"]
        Resource = "*"
      }
    ]
  })
}

output "instance_id" { value = aws_instance.target.id }
output "ecr_repository_url" { value = aws_ecr_repository.mitigation.repository_url }
output "task_role_arn" { value = aws_iam_role.task.arn }
output "sendcommand_role_arn" { value = aws_iam_role.sendcommand.arn }
output "untagged_instance_id" { value = aws_instance.untagged.id }
