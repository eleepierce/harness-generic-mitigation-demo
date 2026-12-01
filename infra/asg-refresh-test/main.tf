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

# Disposable test target for the asg-refresh mitigation (PLATSRE-1296; question from an ARB attendee:
# "can an off-host mitigation do instance-level ASG actions such as StartInstanceRefresh?").
#
# Own directory and own state, so `terraform destroy` here removes only this and never touches infra/.
# Deliberately a NEW 1-instance ASG: the only other ASG in the account is the EKS node group the
# Harness delegate itself runs on, which must never be a refresh target.
#
#   cd infra/asg-refresh-test && terraform init && terraform apply
#   ... run the mitigation ...
#   terraform destroy

locals {
  vpc_id             = "vpc-03e74700845a3fd3e"
  private_subnet_ids = ["subnet-0a53a43b9278b1b7b", "subnet-0e03fe41c740515df"]
  asg_name           = "harness-poc-asg-refresh-test"
  mitigation_name    = "asg-refresh"
  tags = {
    purpose  = "platsre-1296"
    owner    = "eleepierce"
    teardown = "terraform destroy in infra/asg-refresh-test"
  }
}

data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# No rules at all: the test instances need no network, no key pair and no instance profile.
resource "aws_security_group" "asg_test" {
  name        = "${local.asg_name}-sg"
  description = "asg-refresh test instances: no ingress, no egress"
  vpc_id      = local.vpc_id
  tags        = local.tags
}

resource "aws_launch_template" "asg_test" {
  name_prefix   = "${local.asg_name}-"
  image_id      = data.aws_ssm_parameter.al2023_ami.value
  instance_type = "t3.micro"

  vpc_security_group_ids = [aws_security_group.asg_test.id]

  metadata_options {
    http_tokens = "required"
  }

  tag_specifications {
    resource_type = "instance"
    tags          = merge(local.tags, { Name = local.asg_name })
  }
}

resource "aws_autoscaling_group" "asg_test" {
  name                = local.asg_name
  min_size            = 1
  max_size            = 1
  desired_capacity    = 1
  vpc_zone_identifier = local.private_subnet_ids
  health_check_type   = "EC2"

  launch_template {
    id      = aws_launch_template.asg_test.id
    version = "$Latest"
  }

  dynamic "tag" {
    for_each = local.tags
    content {
      key                 = tag.key
      value               = tag.value
      propagate_at_launch = false
    }
  }
}

# ECR repo the launcher derives from the mitigation name: harness-poc/<name>.
resource "aws_ecr_repository" "mitigation" {
  name                 = "harness-poc/${local.mitigation_name}"
  image_tag_mutability = "MUTABLE"
  force_delete         = true
  tags                 = local.tags
}

# Task role the launcher derives from the mitigation name: harness-poc-mitigation-<name>.
# Same trust policy as the existing empty roles; unlike them it carries ONE narrow policy.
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

resource "aws_iam_role_policy" "task" {
  name = "asg-refresh-one-group"
  role = aws_iam_role.task.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # The only write: start a refresh, on exactly this group.
        Sid      = "StartRefreshOnTheTestGroupOnly"
        Effect   = "Allow"
        Action   = ["autoscaling:StartInstanceRefresh"]
        Resource = aws_autoscaling_group.asg_test.arn
      },
      {
        # Read-only. These two actions do not support resource-level permissions, hence "*".
        Sid      = "ReadOnlyDescribe"
        Effect   = "Allow"
        Action   = ["autoscaling:DescribeAutoScalingGroups", "autoscaling:DescribeInstanceRefreshes"]
        Resource = "*"
      }
    ]
  })
}

output "asg_name" { value = aws_autoscaling_group.asg_test.name }
output "asg_arn" { value = aws_autoscaling_group.asg_test.arn }
output "ecr_repository_url" { value = aws_ecr_repository.mitigation.repository_url }
output "task_role_arn" { value = aws_iam_role.task.arn }
