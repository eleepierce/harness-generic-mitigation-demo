#!/usr/bin/env bash
# ec2-ssm-run: run ONE fixed, read-only action ON an EC2 host, from Harness, through SSM.
#
# Test for PLATSRE-2349 (can a Harness pipeline execute a mitigation on an EC2 host?). The
# container runs off-host as an ECS task; the only thing that touches the host is SSM Agent,
# driven by ssm:SendCommand.
#
# Identity (v1.2.0+): the ECS task role can only sts:AssumeRole into ROLE_ARN. That role carries
# the narrow grant (SendCommand for the vetted document, only to instances with a given
# platform:role tag). The session name is built from the ECS task ID so CloudTrail on the
# target side can be tied back to the Harness run. With ROLE_ARN unset the task role is used
# directly (v1.1.0 behaviour).
#
# What runs on the host is fixed in this image on purpose: an operator picks the target, not
# what runs. Fixed modes:
#   MODE=run-docker-image (default, v1.1.0+)
#       Sends the real twilio-ec2-run-docker-image document (the ABBA/owl path) with the signed
#       standard-list-containers:1.2.0 image. The document pulls admin-verifier, checks the
#       cosign signature, then runs the image with the host docker.sock (`docker ps -a`).
#   MODE=shell
#       AWS-RunShellScript with hostname/uptime/id. NOT permitted by the narrow grant: use it
#       with EXPECT_DENIED=true to prove the grant refuses it.
#   MODE=other-doc (v1.2.0+)
#       AWS-GatherSoftwareInventory, a harmless AWS document that is not the vetted one. Only
#       meaningful with EXPECT_DENIED=true: proves the grant refuses any other document.
#
# Config arrives as env vars (the wrapper decodes MITIGATION_ENV_JSON_B64):
#   INSTANCE_ID        one of    the EC2 instance to run on (i-...)
#   TARGET_TAG_VALUE   one of    (v1.3.0+) instead of one instance, send with SSM --targets
#                                tag:<TARGET_TAG_KEY>=<value>: SSM picks the instances, and
#                                MAX_CONCURRENCY / MAX_ERRORS control the rollout
#   TARGET_TAG_KEY     optional  default platform:role
#   MAX_CONCURRENCY    optional  default 1 (one host at a time)
#   MAX_ERRORS         optional  default 0 (stop after the first failed host)
#   ROLE_ARN           optional  role to assume before calling SSM (the narrow-grant role)
#   MODE               optional  run-docker-image (default) | shell | other-doc
#   EXPECT_DENIED      optional  true = a negative test: success means IAM refused the call
#                                (EC2_SSM_RUN_DENIED_AS_EXPECTED), an allowed call is a failure
#   WAIT_MAX_SECONDS   optional  default 240 (the launcher stops the task at 300s)
#   SSM_REGION         optional  default: the task's AWS_REGION, else us-east-1
#
# Result tokens: EC2_SSM_RUN_OK, EC2_SSM_RUN_FAILED, EC2_SSM_RUN_TIMEOUT,
#                EC2_SSM_RUN_DENIED_AS_EXPECTED, EC2_SSM_RUN_UNEXPECTEDLY_ALLOWED.
set -euo pipefail

MODE="${MODE:-run-docker-image}"
ROLE_ARN="${ROLE_ARN:-}"
EXPECT_DENIED="${EXPECT_DENIED:-false}"
WAIT_MAX_SECONDS="${WAIT_MAX_SECONDS:-240}"
REGION="${SSM_REGION:-${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}}"
POLL_INTERVAL=5

# Fixed in the image. Must match the document's allowedPattern (registry.twilio.com/...);
# the document itself falls back to the OTK ECR copy when registry.twilio.com is unreachable.
TARGET_IMAGE="registry.twilio.com/twilio-internal/generic-mitigation-scripts/standard-list-containers:1.2.0"

log() { echo "[ec2-ssm-run] $*"; }

INSTANCE_ID="${INSTANCE_ID:-}"
TARGET_TAG_KEY="${TARGET_TAG_KEY:-platform:role}"
TARGET_TAG_VALUE="${TARGET_TAG_VALUE:-}"
MAX_CONCURRENCY="${MAX_CONCURRENCY:-1}"
MAX_ERRORS="${MAX_ERRORS:-0}"

if [[ -z "$INSTANCE_ID" && -z "$TARGET_TAG_VALUE" ]] || [[ -n "$INSTANCE_ID" && -n "$TARGET_TAG_VALUE" ]]; then
  echo "Error: set exactly one of INSTANCE_ID or TARGET_TAG_VALUE"
  exit 1
fi
if [[ -n "$INSTANCE_ID" ]]; then
  [[ "$INSTANCE_ID" =~ ^i-[0-9a-f]{8,17}$ ]] || { echo "Error: INSTANCE_ID must look like i-0123456789abcdef0"; exit 1; }
  TARGET_DESC="$INSTANCE_ID"
  TARGET_ARGS=(--instance-ids "$INSTANCE_ID")
else
  [[ "$TARGET_TAG_KEY" =~ ^[A-Za-z0-9_.:/=+@-]{1,128}$ ]] || { echo "Error: TARGET_TAG_KEY has unsupported characters"; exit 1; }
  [[ "$TARGET_TAG_VALUE" =~ ^[A-Za-z0-9_.:/=+@-]{1,255}$ ]] || { echo "Error: TARGET_TAG_VALUE has unsupported characters"; exit 1; }
  [[ "$MAX_CONCURRENCY" =~ ^([1-9][0-9]{0,2}|[1-9][0-9]?%|100%)$ ]] || { echo "Error: MAX_CONCURRENCY must be a number or a percentage"; exit 1; }
  [[ "$MAX_ERRORS" =~ ^([0-9]{1,3}|[0-9]{1,2}%|100%)$ ]] || { echo "Error: MAX_ERRORS must be a number or a percentage"; exit 1; }
  TARGET_DESC="tag:${TARGET_TAG_KEY}=${TARGET_TAG_VALUE} (max-concurrency ${MAX_CONCURRENCY}, max-errors ${MAX_ERRORS})"
  TARGET_ARGS=(--targets "Key=tag:${TARGET_TAG_KEY},Values=${TARGET_TAG_VALUE}"
               --max-concurrency "$MAX_CONCURRENCY" --max-errors "$MAX_ERRORS")
fi
case "$WAIT_MAX_SECONDS" in ''|*[!0-9]*) echo "Error: WAIT_MAX_SECONDS must be an integer"; exit 1;; esac
case "$EXPECT_DENIED" in true|false) ;; *) echo "Error: EXPECT_DENIED must be true or false"; exit 1;; esac
[[ -z "$ROLE_ARN" || "$ROLE_ARN" =~ ^arn:aws:iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$ ]] \
  || { echo "Error: ROLE_ARN is not a valid IAM role ARN"; exit 1; }

TICKET="${MITIGATION_TICKET_ID:-}"
# The document only accepts ABC-123, inc-12345 or pd-1234567 (or empty).
[[ -z "$TICKET" || "$TICKET" =~ ^([A-Za-z]+-[0-9]+|inc-[0-9]{5}|pd-[0-9]{7})$ ]] \
  || { echo "Error: MITIGATION_TICKET_ID '$TICKET' is not a format the document accepts"; exit 1; }

case "$MODE" in
  run-docker-image)
    DOCUMENT=twilio-ec2-run-docker-image
    PARAMS=$(jq -cn --arg img "$TARGET_IMAGE" --arg t "$TICKET" '{ImageName:[$img],Ticket:[$t]}')
    ;;
  shell)
    DOCUMENT=AWS-RunShellScript
    PARAMS='{"commands":["echo host=$(hostname)","uptime","id","head -2 /etc/os-release"]}'
    ;;
  other-doc)
    DOCUMENT=AWS-GatherSoftwareInventory
    PARAMS='{}'
    ;;
  *) echo "Error: MODE must be run-docker-image, shell or other-doc"; exit 1;;
esac

log "mode=$MODE document=$DOCUMENT target=$TARGET_DESC region=$REGION ticket=${TICKET:-none} expect_denied=$EXPECT_DENIED"
log "task identity: $(aws sts get-caller-identity --region "$REGION" --query Arn --output text)"

# --- Assume the narrow-grant role --------------------------------------------------------
if [[ -n "$ROLE_ARN" ]]; then
  TASK_ID=""
  if [[ -n "${ECS_CONTAINER_METADATA_URI_V4:-}" ]]; then
    TASK_ID=$(wget -qO- -T 5 "${ECS_CONTAINER_METADATA_URI_V4}/task" 2>/dev/null \
      | jq -r '.TaskARN // empty | split("/") | last' 2>/dev/null || true)
  fi
  # Session names allow [\w+=,.@-], 2-64 chars; the role's trust requires the "ec2ssm-" prefix.
  SESSION_NAME=$(printf 'ec2ssm-%s-%s' "${TICKET:-noticket}" "${TASK_ID:-local}" | tr -c 'A-Za-z0-9+=,.@_-' '-' | cut -c1-64)
  log "assuming $ROLE_ARN as session $SESSION_NAME"
  CREDS=$(aws sts assume-role --region "$REGION" --role-arn "$ROLE_ARN" \
    --role-session-name "$SESSION_NAME" --duration-seconds 900 --output json)
  AWS_ACCESS_KEY_ID=$(jq -r .Credentials.AccessKeyId <<<"$CREDS")
  AWS_SECRET_ACCESS_KEY=$(jq -r .Credentials.SecretAccessKey <<<"$CREDS")
  AWS_SESSION_TOKEN=$(jq -r .Credentials.SessionToken <<<"$CREDS")
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  unset CREDS
  log "assumed identity: $(aws sts get-caller-identity --region "$REGION" --query Arn --output text)"
fi
log "parameters: $PARAMS"

COMMENT="generic-mitigation ec2-ssm-run ticket=${TICKET:-none}"

# --- Send ---------------------------------------------------------------------------------
ERR_FILE=$(mktemp)
trap 'rm -f "$ERR_FILE"' EXIT
set +e
SEND_OUT=$(aws ssm send-command --region "$REGION" \
  "${TARGET_ARGS[@]}" \
  --document-name "$DOCUMENT" \
  --comment "${COMMENT:0:100}" \
  --parameters "$PARAMS" \
  --output json 2>"$ERR_FILE")
send_rc=$?
set -e

if (( send_rc != 0 )); then
  send_err=$(<"$ERR_FILE")
  if [[ "$EXPECT_DENIED" == true && "$send_err" == *AccessDeniedException* ]]; then
    log "send-command refused by IAM: $send_err"
    echo "EC2_SSM_RUN_DENIED_AS_EXPECTED: $DOCUMENT to $TARGET_DESC refused (AccessDeniedException)"
    exit 0
  fi
  echo "EC2_SSM_RUN_FAILED: send-command: $send_err"
  exit 1
fi

CMD_ID=$(jq -r .Command.CommandId <<<"$SEND_OUT")
log "command id: $CMD_ID"

if [[ "$EXPECT_DENIED" == true ]]; then
  # With --instance-ids, IAM refuses at the API (handled above). With --targets, the API call
  # is accepted and SSM checks each resolved instance afterwards: a refused host shows
  # Status=Failed, StatusDetails=AccessDenied and never starts (v1.3.1+). So in tag mode,
  # wait for the per-host results and pass only if every host was refused.
  if [[ -n "$TARGET_TAG_VALUE" ]]; then
    log "API accepted command $CMD_ID; checking per-host authorization"
    start=$(date +%s)
    while (( $(date +%s) - start < WAIT_MAX_SECONDS )); do
      sleep "$POLL_INTERVAL"
      INV=$(aws ssm list-command-invocations --region "$REGION" --command-id "$CMD_ID" --details --output json 2>/dev/null) || continue
      n=$(jq '.CommandInvocations | length' <<<"$INV")
      if (( n == 0 )); then
        (( $(date +%s) - start > 60 )) && { echo "EC2_SSM_RUN_FAILED: inconclusive, tag matched no instances (command $CMD_ID)"; exit 1; }
        continue
      fi
      busy=$(jq '[.CommandInvocations[] | select(.Status == "Pending" or .Status == "InProgress" or .Status == "Delayed")] | length' <<<"$INV")
      (( busy == 0 )) && break
    done
    log "----- per host: instance status detail started -----"
    jq -r '.CommandInvocations[] | [.InstanceId, .Status, .StatusDetails, (.CommandPlugins[0].ResponseStartDateTime // "never")] | @tsv' <<<"$INV"
    n=$(jq '.CommandInvocations | length' <<<"$INV")
    refused=$(jq '[.CommandInvocations[] | select(.StatusDetails == "AccessDenied" and (.CommandPlugins[0].ResponseStartDateTime // null) == null)] | length' <<<"$INV")
    if (( n > 0 && refused == n )); then
      echo "EC2_SSM_RUN_DENIED_AS_EXPECTED: $DOCUMENT to $TARGET_DESC accepted at the API but refused on all $n host(s) (AccessDenied, never started)"
      exit 0
    fi
    echo "EC2_SSM_RUN_UNEXPECTEDLY_ALLOWED: $DOCUMENT to $TARGET_DESC: $((n - refused)) of $n host(s) not refused (command $CMD_ID)"
    exit 1
  fi
  echo "EC2_SSM_RUN_UNEXPECTEDLY_ALLOWED: $DOCUMENT to $TARGET_DESC was accepted as command $CMD_ID"
  exit 1
fi

# --- Wait (tag targets) ---------------------------------------------------------------------
# SSM resolves the tag to instances and rolls out per MAX_CONCURRENCY/MAX_ERRORS. The narrow
# grant only allows the invocation reads (not ssm:ListCommands), so poll per-host results:
# done when at least one host is listed and none is still pending. No host after 60s = the tag
# matched nothing.
if [[ -n "$TARGET_TAG_VALUE" ]]; then
  start=$(date +%s)
  deadline=$(( start + WAIT_MAX_SECONDS ))
  done_=false
  while (( $(date +%s) < deadline )); do
    sleep "$POLL_INTERVAL"
    INV=$(aws ssm list-command-invocations --region "$REGION" --command-id "$CMD_ID" --details --output json 2>/dev/null) || continue
    n=$(jq '.CommandInvocations | length' <<<"$INV")
    busy=$(jq '[.CommandInvocations[] | select(.Status == "Pending" or .Status == "InProgress" or .Status == "Delayed")] | length' <<<"$INV")
    if (( n == 0 )); then
      (( $(date +%s) - start > 60 )) && { echo "EC2_SSM_RUN_FAILED: tag matched no instances (command $CMD_ID)"; exit 1; }
      log "waiting for SSM to resolve targets"; continue
    fi
    log "hosts=$n still-running=$busy"
    (( busy == 0 )) && { done_=true; break; }
  done
  if [[ "$done_" != true ]]; then
    echo "EC2_SSM_RUN_TIMEOUT: command $CMD_ID still running after ${WAIT_MAX_SECONDS}s"
    exit 1
  fi
  log "----- per host: instance status detail start finish -----"
  jq -r '.CommandInvocations[] | [.InstanceId, .Status, .StatusDetails, (.CommandPlugins[0].ResponseStartDateTime // "-"), (.CommandPlugins[0].ResponseFinishDateTime // "-")] | @tsv' <<<"$INV"
  failed=$(jq '[.CommandInvocations[] | select(.Status != "Success")] | length' <<<"$INV")
  if (( failed == 0 )); then
    echo "EC2_SSM_RUN_OK: $DOCUMENT ran on $TARGET_DESC via SSM command $CMD_ID ($n host(s))"
  else
    echo "EC2_SSM_RUN_FAILED: $failed of $n host(s) did not succeed, document=$DOCUMENT command=$CMD_ID"
    exit 1
  fi
  exit 0
fi

# --- Wait ---------------------------------------------------------------------------------
deadline=$(( $(date +%s) + WAIT_MAX_SECONDS ))
status=Pending
while (( $(date +%s) < deadline )); do
  sleep "$POLL_INTERVAL"
  OUT=$(aws ssm get-command-invocation --region "$REGION" --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" --output json 2>/dev/null) || continue
  status=$(jq -r .Status <<<"$OUT")
  case "$status" in
    Pending|InProgress|Delayed) log "status=$status"; continue;;
    *) break;;
  esac
done

if [[ "$status" == Pending || "$status" == InProgress || "$status" == Delayed ]]; then
  echo "EC2_SSM_RUN_TIMEOUT: command $CMD_ID still $status after ${WAIT_MAX_SECONDS}s"
  exit 1
fi

log "----- host stdout -----"
jq -r .StandardOutputContent <<<"$OUT"
err=$(jq -r .StandardErrorContent <<<"$OUT")
[[ -n "$err" ]] && { log "----- host stderr -----"; echo "$err"; }
log "status=$status exit=$(jq -r .ResponseCode <<<"$OUT")"

if [[ "$status" == Success ]]; then
  echo "EC2_SSM_RUN_OK: $DOCUMENT ran on $INSTANCE_ID via SSM command $CMD_ID"
else
  echo "EC2_SSM_RUN_FAILED: status=$status document=$DOCUMENT command=$CMD_ID"
  exit 1
fi
