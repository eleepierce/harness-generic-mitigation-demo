# ecs-launcher-identity

A dedicated AWS identity for the CND-ECS mitigation launcher, used by the `ecslauncherproto` and
`ecslauncherprotoapprovaltest` pipelines. It replaces the EKS node role.

## Why

The launcher's step-group pod used to take its AWS credentials from the `harness-poc` node role
(`eksctl-harness-poc-nodegroup-ng-ge-NodeInstanceRole-hnViZ5iMEh0E`). That role carried the inline policy
`harness-poc-ecs-mitigation-launch`. The nodes allow pods to reach IMDSv2 (hop limit 2), so **any pod on
those nodes** could register task definitions, run ECS tasks and pass `harness-poc-mitigation-*` roles.

CloudTrail (2026-09-15 to 2026-12-14) shows only the launcher used those permissions through the node role.

## What this creates

| Resource | Name |
|---|---|
| Namespace | `ecs-mitigation-launcher` |
| ServiceAccount (IRSA-annotated, no API token mounted) | `ecs-mitigation-launcher/ecs-mitigation-launcher` |
| IAM role, trusted only by that ServiceAccount via the cluster OIDC provider | `harness-poc-ecs-mitigation-launcher` |
| Inline policy | `ecs-mitigation-launch` |

The policy matches the node role's old one with these changes:
- `ecs:RunTask` is limited to `harness-poc-*` task families on the `harness-poc-mitigation` cluster. Before, it had no resource scope.
- `ecs:DescribeTasks` and `ecs:StopTask` are limited to tasks on that cluster.
- The logs actions are limited to `/ecs/harness-poc-mitigation/*`, except `DescribeLogGroups`, which can't be scoped.
- `ecs:ListTasks` and `ecs:DescribeClusters` are dropped because the launcher never calls them.
- ECR read on `harness-poc/*` is added, because the verify step's cosign used to get it from the node role.

## Cutover order

Each step is checked before the next one starts.

1. Run `terraform apply` here, using the `cnd-eleepierce-sandbox:Standard_Administrator` profile.
2. Update both pipelines in Harness from `harness/ecs-launcher-proto-pipeline.yaml` and
   `harness/ecs-launcher-proto-approvaltest-pipeline.yaml`. The change is the step group's namespace, plus
   adding `serviceAccountName`.
3. Run `ecslauncherproto` once in dev, for example with `mitigation_name=redis-check`. The log line
   `caller identity` must show `assumed-role/harness-poc-ecs-mitigation-launcher/...`.
4. Remove the node role's inline policy:
   ```
   aws iam delete-role-policy \
     --role-name eksctl-harness-poc-nodegroup-ng-ge-NodeInstanceRole-hnViZ5iMEh0E \
     --policy-name harness-poc-ecs-mitigation-launch
   ```
5. Run the pipeline again. It must still pass.
6. Check that a pod in another namespace can no longer launch. Use the IAM policy simulator on the node role
   for `ecs:RunTask` and `iam:PassRole`; both should be `implicitDeny`.

## Rollback

Restore the node role's policy from `node-role-launch-policy.backup.json`:
```
aws iam put-role-policy \
  --role-name eksctl-harness-poc-nodegroup-ng-ge-NodeInstanceRole-hnViZ5iMEh0E \
  --policy-name harness-poc-ecs-mitigation-launch \
  --policy-document file://node-role-launch-policy.backup.json
```
Then set both pipelines' step group back to `namespace: default` with no `serviceAccountName`.

## Not changed on purpose

The node hop limit stays at 2. The Harness delegate (its AWS connector is `InheritFromDelegate`) and the
K8s-template mitigations still use node-role credentials. After step 4, other pods can still reach IMDS,
but the node role has no ECS launch or `PassRole` rights left.
