#!/usr/bin/env bash
#
# switch-lib.sh - functions shared by switch-to-low-cost.sh and teardown.sh.
#
# SOURCE this file, do not run it:   source "$(dirname "$0")/lib/switch-lib.sh"
# It sets no shell options and exits nothing; every function returns a status.
# Functions call `aws` only, so tests can put a stub `aws` first on PATH.
#
# SAFETY: nothing here calls delete-db-instance. Stacks 01-iam, 03-ecr and
# 08-frontend are never created, deleted or updated by these helpers, except
# that change_set_is_safe only READS a change set that a caller built for 08.
#
# Requires: aws, jq.

AWS_REGION="${AWS_REGION:-ap-southeast-1}"

# ---- stack state helpers -----------------------------------------------------

# sl_stack_exists <stack-name>: exit 0 when the stack exists (any status).
sl_stack_exists() {
  aws cloudformation describe-stacks --region "${AWS_REGION}" --stack-name "$1" >/dev/null 2>&1
}

# sl_stack_status <stack-name>: print the status, or "NONE" when absent.
sl_stack_status() {
  local s
  s="$(aws cloudformation describe-stacks --region "${AWS_REGION}" --stack-name "$1" \
        --query 'Stacks[0].StackStatus' --output text 2>/dev/null)" || s=""
  [[ -n "${s}" && "${s}" != "None" ]] && echo "${s}" || echo "NONE"
}

# sl_stack_creation_time <stack-name>: print CreationTime (ISO 8601), empty when absent.
sl_stack_creation_time() {
  local t
  t="$(aws cloudformation describe-stacks --region "${AWS_REGION}" --stack-name "$1" \
        --query 'Stacks[0].CreationTime' --output text 2>/dev/null)" || t=""
  [[ "${t}" == "None" ]] && t=""
  echo "${t}"
}

# sl_stack_reason <stack-name>: print StackStatusReason (empty when none).
sl_stack_reason() {
  local r
  r="$(aws cloudformation describe-stacks --region "${AWS_REGION}" --stack-name "$1" \
        --query 'Stacks[0].StackStatusReason' --output text 2>/dev/null)" || r=""
  [[ "${r}" == "None" ]] && r=""
  echo "${r}"
}

# sl_stack_id <stack-name>: print the StackId, empty when absent.
sl_stack_id() {
  local i
  i="$(aws cloudformation describe-stacks --region "${AWS_REGION}" --stack-name "$1" \
        --query 'Stacks[0].StackId' --output text 2>/dev/null)" || i=""
  [[ "${i}" == "None" ]] && i=""
  echo "${i}"
}

# sl_ts_epoch <iso8601>: print epoch seconds (fractions and zone offset handled).
sl_ts_epoch() {
  local t="${1%%.*}"            # drop fractional seconds
  local z="${1#"${t}"}"         # remainder, may hold ".123+00:00" or "+00:00" or "Z"
  if [[ "${z}" == *[+-][0-9][0-9]:[0-9][0-9] ]]; then t="${t}${z: -6}"
  elif [[ "${t}" == *[+-][0-9][0-9]:[0-9][0-9] ]]; then :   # no fraction: offset already in $t
  else t="${t%Z}Z"; fi
  date -u -d "${t}" +%s 2>/dev/null
}

# sl_stack_target_state <stack-name> <startedAt>
# Print one of:
#   ABSENT         stack does not exist (delete step done, redeploy step not done)
#   RECREATED      CREATE_COMPLETE/UPDATE_COMPLETE and CreationTime later than startedAt
#                  (redeploy step done; delete step also done, it was redeployed)
#   OLD            *_COMPLETE (CREATE/UPDATE) with CreationTime at or before startedAt
#                  (still the pre-switch stack: delete step not done)
#   FAILED         *_FAILED, ROLLBACK_COMPLETE or DELETE_FAILED: neither state, report it
#   IN_PROGRESS    any *_IN_PROGRESS status: caller waits or stops
#   OTHER          anything else (e.g. UPDATE_ROLLBACK_COMPLETE, IMPORT_*)
sl_stack_target_state() {
  local name="$1" started="$2" status created ce se
  status="$(sl_stack_status "${name}")"
  case "${status}" in
    NONE) echo "ABSENT"; return 0 ;;
    *_FAILED|ROLLBACK_COMPLETE|DELETE_FAILED) echo "FAILED"; return 0 ;;
    *_IN_PROGRESS) echo "IN_PROGRESS"; return 0 ;;
    CREATE_COMPLETE|UPDATE_COMPLETE)
      created="$(sl_stack_creation_time "${name}")"
      ce="$(sl_ts_epoch "${created}")"; se="$(sl_ts_epoch "${started}")"
      if [[ -n "${ce}" && -n "${se}" && "${ce}" -gt "${se}" ]]; then
        echo "RECREATED"
      else
        echo "OLD"
      fi
      return 0 ;;
    *) echo "OTHER"; return 0 ;;
  esac
}

# sl_delete_step_done <stack-name> <startedAt>: exit 0 when the delete step is complete.
sl_delete_step_done() {
  case "$(sl_stack_target_state "$1" "$2")" in ABSENT|RECREATED) return 0 ;; *) return 1 ;; esac
}

# sl_redeploy_step_done <stack-name> <startedAt>: exit 0 when the redeploy step is complete.
sl_redeploy_step_done() {
  [[ "$(sl_stack_target_state "$1" "$2")" == "RECREATED" ]]
}

# sl_report_failed_stack <stack-name>: print status, reason and failed resources to stderr.
sl_report_failed_stack() {
  local name="$1"
  echo "   stack ${name}: $(sl_stack_status "${name}") $(sl_stack_reason "${name}")" >&2
  aws cloudformation describe-stack-events --region "${AWS_REGION}" --stack-name "${name}" \
    --query "StackEvents[?contains(ResourceStatus,'FAILED')].[LogicalResourceId,ResourceStatus,ResourceStatusReason]" \
    --output text 2>/dev/null | head -n 5 | sed 's/^/     failed: /' >&2 || true
}

# ---- snapshot step -----------------------------------------------------------

# snapshot_instances <prefix> <instance-id>...
# Create one snapshot per instance (<instance>-<prefix>-<UTC timestamp>), then wait
# until each is available. Prints the snapshot ids on stdout, one per line. Returns
# non-zero on the first failing command; the caller must stop before deleting stack 04.
snapshot_instances() {
  local prefix="${1:-}" ts inst snap
  local -a snaps=()
  shift || true
  if [[ -z "${prefix}" || $# -eq 0 ]]; then
    echo "snapshot_instances: usage: snapshot_instances <prefix> <instance-id>..." >&2
    return 2
  fi
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  for inst in "$@"; do
    snap="${inst}-${prefix}-${ts}"
    if ! aws rds create-db-snapshot --region "${AWS_REGION}" \
          --db-instance-identifier "${inst}" --db-snapshot-identifier "${snap}" >&2; then
      echo "snapshot_instances: create-db-snapshot failed for ${inst}" >&2
      return 1
    fi
    snaps+=("${snap}")
  done
  for snap in "${snaps[@]}"; do
    if ! aws rds wait db-snapshot-available --region "${AWS_REGION}" \
          --db-snapshot-identifier "${snap}" >&2; then
      echo "snapshot_instances: snapshot ${snap} did not become available" >&2
      return 1
    fi
    echo "${snap}"
  done
}

# ---- ALB wait ----------------------------------------------------------------

# wait_alb_gone <load-balancer-name> [timeout-minutes=15] [poll-seconds=15]
# Return 0 when no load balancer with that name exists. On timeout print the ARN
# and return 1 (caller must not delete any stack).
wait_alb_gone() {
  local name="$1" minutes="${2:-15}" poll="${3:-15}" deadline arn
  deadline=$(( $(date +%s) + minutes * 60 ))
  while :; do
    arn="$(aws elbv2 describe-load-balancers --region "${AWS_REGION}" --names "${name}" \
            --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null)" || arn=""
    if [[ -z "${arn}" || "${arn}" == "None" ]]; then
      return 0
    fi
    if (( $(date +%s) >= deadline )); then
      echo "wait_alb_gone: load balancer still exists after ${minutes} minutes: ${arn}" >&2
      return 1
    fi
    sleep "${poll}"
  done
}

# ---- change-set guard --------------------------------------------------------

# change_set_is_safe <stack-name> <change-set-name>
# Read the change set and exit 0 only when it is safe for the frontend stack:
#   reject any Action=Remove
#   reject any Replacement True or Conditional
#   reject any non-Modify Action on the CloudFront distribution, S3 bucket or CloudFront Function
#   reject any Modify on the S3 bucket or CloudFront Function
# Reasons go to stderr. Changes are only inspected, never executed.
change_set_is_safe() {
  local json
  json="$(aws cloudformation describe-change-set --region "${AWS_REGION}" \
            --stack-name "$1" --change-set-name "$2" --output json)" || {
    echo "change_set_is_safe: cannot describe change set $2 on $1" >&2
    return 1
  }
  change_set_json_is_safe "${json}"
}

# change_set_json_is_safe <describe-change-set-json>: the pure evaluator (testable with fixtures).
change_set_json_is_safe() {
  local bad
  bad="$(printf '%s' "$1" | jq -r '
    (.Changes // [])[] | select(.Type == "Resource") | .ResourceChange as $c
    | ($c.ResourceType) as $t
    | ( ["AWS::CloudFront::Distribution","AWS::S3::Bucket","AWS::CloudFront::Function"] | index($t) ) as $guarded
    | if $c.Action == "Remove" then "Remove of \($c.LogicalResourceId) (\($t))"
      elif ($c.Replacement == "True" or $c.Replacement == "Conditional") then "Replacement=\($c.Replacement) of \($c.LogicalResourceId) (\($t))"
      elif ($guarded != null and $c.Action != "Modify") then "\($c.Action) of \($c.LogicalResourceId) (\($t))"
      elif ($guarded != null and $t != "AWS::CloudFront::Distribution") then "Modify of \($c.LogicalResourceId) (\($t))"
      else empty end' 2>&1)" || { echo "change_set_is_safe: cannot parse change set" >&2; return 1; }
  if [[ -n "${bad}" ]]; then
    echo "change_set_is_safe: rejected:" >&2
    printf '%s\n' "${bad}" | sed 's/^/   /' >&2
    return 1
  fi
  return 0
}

# ---- state file helpers ------------------------------------------------------

# sl_state_file <env>: path of the state file (under the gitignored .tmp/).
sl_state_file() {
  local root
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
  echo "${root}/.tmp/switch-state-$1.json"
}

# sl_state_init <env> <profile-file> <startedAt>: create the file; refuse when one exists for another profile.
sl_state_init() {
  local f; f="$(sl_state_file "$1")"
  mkdir -p "$(dirname "${f}")"
  if [[ -f "${f}" ]]; then
    local existing; existing="$(jq -r '.profileFile // ""' "${f}")"
    if [[ "${existing}" != "$2" ]]; then
      echo "state file ${f} belongs to profile '${existing}', not '$2'. Refusing to start." >&2
      return 1
    fi
    return 0
  fi
  jq -n --arg p "$2" --arg s "$3" '{
    profileFile: $p, startedAt: $s,
    frontend: {}, untouched: {}, replicas: {}, snapshots: [],
    backup: {verified: false},
    checkpoints: {deleted: [], restored: [], countsMatched: false, servicesStarted: false, albRepointed: false},
    outage: {start: null, end: null}
  }' > "${f}"
}

# sl_state_get <env> <jq-filter>: print the raw value (empty for null or missing file).
sl_state_get() {
  local f; f="$(sl_state_file "$1")"
  [[ -f "${f}" ]] || return 0
  jq -r "(${2}) // empty" "${f}"
}

# sl_state_set <env> <jq-filter> [jq-args...]: apply an update filter atomically,
# e.g.  sl_state_set prod '.backup.verified = true'
#       sl_state_set prod '.checkpoints.deleted += [$s]' --arg s 09-observability
sl_state_set() {
  local env="$1" filter="$2" f tmp; shift 2
  f="$(sl_state_file "${env}")"
  [[ -f "${f}" ]] || { echo "state file ${f} does not exist" >&2; return 1; }
  tmp="${f}.tmp.$$"
  if jq "$@" "${filter}" "${f}" > "${tmp}"; then
    mv "${tmp}" "${f}"
  else
    rm -f "${tmp}"
    return 1
  fi
}

# sl_state_has <env> <jq-filter>: exit 0 when the filter yields true (checkpoint test),
# e.g.  sl_state_has prod '.checkpoints.deleted | index("09-observability") != null'
sl_state_has() {
  local f; f="$(sl_state_file "$1")"
  [[ -f "${f}" ]] || return 1
  jq -e "${2}" "${f}" >/dev/null 2>&1
}
