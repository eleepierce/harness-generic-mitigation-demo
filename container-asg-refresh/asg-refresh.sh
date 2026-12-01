#!/usr/bin/env bash
# asg-refresh: roll the instances of ONE Auto Scaling Group with StartInstanceRefresh.
#
# An off-host mitigation that is a pure AWS API call: nothing runs on the instances, so there is no
# SSM session and no host access. The AWS identity is the ECS task role
# (harness-poc-mitigation-asg-refresh), which is scoped to StartInstanceRefresh on one ASG ARN.
#
# Config arrives as env vars (the wrapper decodes MITIGATION_ENV_JSON_B64):
#   ASG_NAME                 required  the Auto Scaling Group to refresh
#   MODE                     optional  plan (default, read-only) | execute
#   MIN_HEALTHY_PERCENTAGE   optional  default 90
#   INSTANCE_WARMUP          optional  seconds, default 60
#   WAIT_MAX_SECONDS         optional  how long to follow the refresh, default 900
#   ASG_REGION               optional  default: the task's AWS_REGION, else us-east-1
#
# Result tokens (grep-able in the logs): ASG_REFRESH_PLAN_OK, ASG_REFRESH_OK, ASG_REFRESH_BLOCKED,
# ASG_REFRESH_FAILED, ASG_NOT_FOUND.
set -euo pipefail

MODE="${MODE:-plan}"
MIN_HEALTHY_PERCENTAGE="${MIN_HEALTHY_PERCENTAGE:-90}"
INSTANCE_WARMUP="${INSTANCE_WARMUP:-60}"
WAIT_MAX_SECONDS="${WAIT_MAX_SECONDS:-900}"
REGION="${ASG_REGION:-${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}}"
POLL_INTERVAL=15

log() { echo "[asg-refresh] $*"; }

if [[ -z "${ASG_NAME:-}" ]]; then
  echo "Error: Required environment variable not set"
  echo "Required: ASG_NAME"
  exit 1
fi
case "$ASG_NAME" in
  *[!A-Za-z0-9._-]*) echo "Error: ASG_NAME may contain only letters, digits, '.', '_' and '-'"; exit 1;;
esac
case "$MODE" in
  plan|execute) ;;
  *) echo "Error: MODE must be 'plan' or 'execute' (got '$MODE')"; exit 1;;
esac
for v in MIN_HEALTHY_PERCENTAGE INSTANCE_WARMUP WAIT_MAX_SECONDS; do
  case "${!v}" in
    ''|*[!0-9]*) echo "Error: $v must be a non-negative integer (got '${!v}')"; exit 1;;
  esac
done
if (( MIN_HEALTHY_PERCENTAGE > 100 )); then
  echo "Error: MIN_HEALTHY_PERCENTAGE must be 0-100"; exit 1
fi

awsas() { aws autoscaling --region "$REGION" "$@"; }

log "mode=$MODE asg=$ASG_NAME region=$REGION"
log "caller identity: $(aws sts get-caller-identity --region "$REGION" --query Arn --output text)"

# ---- preflight: the ASG must exist ----
ASG_JSON=$(awsas describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" --output json)
if [[ "$(jq '.AutoScalingGroups | length' <<<"$ASG_JSON")" -eq 0 ]]; then
  echo "ASG_NOT_FOUND: no Auto Scaling Group named '$ASG_NAME' in $REGION"
  exit 1
fi

BEFORE_IDS=$(jq -r '[.AutoScalingGroups[0].Instances[].InstanceId] | sort | join(",")' <<<"$ASG_JSON")
log "group: min=$(jq -r '.AutoScalingGroups[0].MinSize' <<<"$ASG_JSON") desired=$(jq -r '.AutoScalingGroups[0].DesiredCapacity' <<<"$ASG_JSON") max=$(jq -r '.AutoScalingGroups[0].MaxSize' <<<"$ASG_JSON")"
log "instances ($(jq '.AutoScalingGroups[0].Instances | length' <<<"$ASG_JSON")):"
jq -r '.AutoScalingGroups[0].Instances[] | "    \(.InstanceId)  \(.LifecycleState)  \(.HealthStatus)  \(.AvailabilityZone)"' <<<"$ASG_JSON"

# ---- preflight: no refresh may already be running ----
REFRESHES=$(awsas describe-instance-refreshes --auto-scaling-group-name "$ASG_NAME" --output json)
ACTIVE=$(jq -r '[.InstanceRefreshes[] | select(.Status=="Pending" or .Status=="InProgress" or .Status=="Cancelling" or .Status=="RollbackInProgress")] | length' <<<"$REFRESHES")
log "recent refreshes:"
jq -r '.InstanceRefreshes[:3][] | "    \(.InstanceRefreshId)  \(.Status)  started=\(.StartTime // "-")"' <<<"$REFRESHES"
if [[ "$ACTIVE" -gt 0 ]]; then
  echo "ASG_REFRESH_BLOCKED: $ACTIVE instance refresh(es) already active on $ASG_NAME; not starting another"
  [[ "$MODE" == "plan" ]] && exit 0
  exit 1
fi

if [[ "$MODE" == "plan" ]]; then
  log "PLAN: would call StartInstanceRefresh on $ASG_NAME (MinHealthyPercentage=$MIN_HEALTHY_PERCENTAGE, InstanceWarmup=${INSTANCE_WARMUP}s)"
  log "PLAN: would replace instances: ${BEFORE_IDS:-none}"
  echo "ASG_REFRESH_PLAN_OK asg=$ASG_NAME instances=${BEFORE_IDS:-none} (nothing changed)"
  exit 0
fi

# ---- execute ----
log "starting instance refresh on $ASG_NAME"
REFRESH_ID=$(awsas start-instance-refresh \
  --auto-scaling-group-name "$ASG_NAME" \
  --preferences "{\"MinHealthyPercentage\":$MIN_HEALTHY_PERCENTAGE,\"InstanceWarmup\":$INSTANCE_WARMUP}" \
  --query InstanceRefreshId --output text)
log "started refresh $REFRESH_ID"

WAITED=0
STATUS=""
while (( WAITED < WAIT_MAX_SECONDS )); do
  sleep "$POLL_INTERVAL"
  WAITED=$((WAITED + POLL_INTERVAL))
  R=$(awsas describe-instance-refreshes --auto-scaling-group-name "$ASG_NAME" --instance-refresh-ids "$REFRESH_ID" --output json)
  STATUS=$(jq -r '.InstanceRefreshes[0].Status' <<<"$R")
  PCT=$(jq -r '.InstanceRefreshes[0].PercentageComplete // 0' <<<"$R")
  log "  t=${WAITED}s status=$STATUS percentComplete=$PCT"
  case "$STATUS" in
    Successful) break;;
    Failed|Cancelled|RollbackSuccessful|RollbackFailed)
      echo "ASG_REFRESH_FAILED: refresh $REFRESH_ID ended as $STATUS: $(jq -r '.InstanceRefreshes[0].StatusReason // "no reason given"' <<<"$R")"
      exit 1;;
  esac
done

if [[ "$STATUS" != "Successful" ]]; then
  echo "ASG_REFRESH_FAILED: refresh $REFRESH_ID still $STATUS after ${WAIT_MAX_SECONDS}s. It was NOT cancelled (this role cannot cancel); it keeps running in AWS."
  exit 2
fi

AFTER_IDS=$(awsas describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
  --query 'AutoScalingGroups[0].Instances[].InstanceId' --output json | jq -r 'sort | join(",")')
log "instances before: ${BEFORE_IDS:-none}"
log "instances after:  ${AFTER_IDS:-none}"
if [[ -n "$BEFORE_IDS" && "$BEFORE_IDS" == "$AFTER_IDS" ]]; then
  echo "ASG_REFRESH_FAILED: refresh reported Successful but the instance set did not change"
  exit 1
fi
echo "ASG_REFRESH_OK asg=$ASG_NAME refresh=$REFRESH_ID before=$BEFORE_IDS after=$AFTER_IDS"
