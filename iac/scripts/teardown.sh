#!/usr/bin/env bash
#
# teardown.sh - delete the RideNow CloudFormation stacks in REVERSE order.
#
# Because later layers import earlier layers' exports, they must be deleted in
# reverse (09 -> 01); CloudFormation refuses to delete a stack whose exports are
# still imported by a live stack.
#
# SAFETY: dry-run by default. Without --apply it only PRINTS the delete plan.
# For prod it additionally requires typing the environment name to confirm.
# RDS DeletionProtection is false, so the data stack deletes without a manual
# unlock; the DeletionPolicy=Snapshot still leaves a final snapshot behind.
#
# Profiles (read from --params <file> with jq '.profile // "prod"'):
#   prod      (default, also when no --params) deletes all nine stacks, 09 -> 01.
#   low-cost  deletes the Changed_Stacks only (09, 07, 06, 05, 04, 02) after the
#             Ingress/ALB is gone, cluster cleanup ran and every RDS instance of
#             stack 04 has an available snapshot. 01, 03 and 08 are left in place.
#             With --all it then asks for the environment name and also empties the
#             frontend bucket and deletes 08, 03, 01 (in that order).
#
# Usage:
#   ./scripts/teardown.sh prod                                   # print plan, delete nothing
#   ./scripts/teardown.sh prod --apply                           # delete 09 -> 01
#   ./scripts/teardown.sh prod --params ../params/low-cost.json [--apply]
#   ./scripts/teardown.sh prod --params ../params/low-cost.json --all [--apply]
#
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV=""
APPLY=0
ALL=0
PARAMS=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --all) ALL=1; shift ;;
    --params)
      [[ $# -ge 2 ]] || { echo "--params needs a file" >&2; exit 1; }
      PARAMS="$2"; shift 2 ;;
    -*) echo "Unknown option: $1" >&2; exit 1 ;;
    *)
      [[ -z "${ENV}" ]] || { echo "Unexpected argument: $1" >&2; exit 1; }
      ENV="$1"; shift ;;
  esac
done
if [[ "${ENV}" != "prod" ]]; then
  echo "Usage: $0 <prod> [--params <file>] [--all] [--apply]" >&2
  exit 1
fi
PROFILE="prod"
if [[ -n "${PARAMS}" ]]; then
  [[ -f "${PARAMS}" ]] || { echo "Params file not found: ${PARAMS}" >&2; exit 1; }
  PROFILE="$(jq -r '.profile // "prod"' "${PARAMS}")"
fi
if [[ "${PROFILE}" != "prod" && "${PROFILE}" != "low-cost" ]]; then
  echo "Unknown profile '${PROFILE}' in ${PARAMS}" >&2
  exit 1
fi
if [[ ${ALL} -eq 1 && "${PROFILE}" != "low-cost" ]]; then
  echo "--all applies to the low-cost profile only (prod already deletes all nine stacks)." >&2
  exit 1
fi
AWS_REGION="${AWS_REGION:-ap-southeast-1}"
export AWS_REGION
# shellcheck source=lib/switch-lib.sh
source "${SCRIPT_DIR}/lib/switch-lib.sh"
# Reverse of the deploy order. 09-observability is deleted first: it imports from
# earlier stacks and nothing imports it. 08-frontend is deployed separately
# (deploy-frontend.sh) and imports nothing. A stack that does not exist is skipped by CloudFormation.
LAYERS=(
  "09-observability"
  "08-frontend"
  "07-eks-addons"
  "06-eks-cluster"
  "05-messaging"
  "04-data"
  "03-ecr"
  "02-network"
  "01-iam"
)

echo "== RideNow IaC teardown =="
echo "   environment : ${ENV}"
echo "   region      : ${AWS_REGION}"
echo "   profile     : ${PROFILE}$([[ ${ALL} -eq 1 ]] && echo ' (--all)')"
echo "   mode        : $([[ ${APPLY} -eq 0 ]] && echo 'DRY RUN (plan only; pass --apply to delete)' || echo 'DELETE')"
if [[ "${PROFILE}" == "low-cost" ]]; then
  LOW_COST_LAYERS=("09-observability" "07-eks-addons" "06-eks-cluster" "05-messaging" "04-data" "02-network")
  ALL_LAYERS=("08-frontend" "03-ecr" "01-iam")
  echo "   order       : ${LOW_COST_LAYERS[*]}$([[ ${ALL} -eq 1 ]] && echo " ${ALL_LAYERS[*]}")"
  [[ ${ALL} -eq 1 ]] || echo "   kept        : 01-iam 03-ecr 08-frontend"
else
  echo "   order       : ${LAYERS[*]}"
fi
echo

if [[ ${APPLY} -eq 1 && "${ENV}" == "prod" ]]; then
  read -r -p "This DELETES the prod environment. Type 'prod' to confirm: " confirm
  if [[ "${confirm}" != "prod" ]]; then
    echo "Aborted." >&2
    exit 1
  fi
fi

# Empty the (versioned) frontend bucket. CloudFormation cannot delete a bucket that
# still holds objects or old versions.
empty_frontend_bucket() {
  local bucket
  bucket="$(aws cloudformation describe-stacks --region "${AWS_REGION}" \
    --stack-name "ridenow-${ENV}-08-frontend" \
    --query "Stacks[0].Outputs[?OutputKey=='BucketName'].OutputValue | [0]" \
    --output text 2>/dev/null | tr -d '\r' || true)"
  if [[ -z "${bucket}" || "${bucket}" == "None" ]]; then
    echo "  no frontend bucket found; nothing to empty."
    return 0
  fi
  echo "+ empty s3://${bucket} (all objects and versions)"
  if [[ ${APPLY} -eq 0 ]]; then
    return 0
  fi
  local batch
  while true; do
    batch="$(aws s3api list-object-versions --region "${AWS_REGION}" --bucket "${bucket}" \
      --max-items 1000 --output json \
      | jq -c '{Objects: ([(.Versions // [])[], (.DeleteMarkers // [])[]] | map({Key: .Key, VersionId: .VersionId})), Quiet: true}')"
    if [[ "$(echo "${batch}" | jq '.Objects | length')" -eq 0 ]]; then
      break
    fi
    aws s3api delete-objects --region "${AWS_REGION}" --bucket "${bucket}" --delete "${batch}" >/dev/null
  done
}

# delete_layer <layer>: delete one stack and wait. Low-cost stops on a failed delete.
delete_layer() {
  local layer="$1" stack_name="ridenow-${ENV}-$1"
  echo "-- ${stack_name} --"
  if [[ "${layer}" == "08-frontend" ]]; then
    empty_frontend_bucket
  fi
  echo "+ aws cloudformation delete-stack --stack-name ${stack_name}"
  if [[ ${APPLY} -eq 1 ]]; then
    aws cloudformation delete-stack --region "${AWS_REGION}" --stack-name "${stack_name}"
    if ! aws cloudformation wait stack-delete-complete --region "${AWS_REGION}" --stack-name "${stack_name}"; then
      echo "Delete of ${stack_name} did not complete. Stopping." >&2
      sl_report_failed_stack "${stack_name}"
      exit 1
    fi
  fi
  echo
}
low_cost_teardown() {
  # 1. Delete the Ingress and wait for the ALB (it holds ENIs that block stack 02).
  echo "-- Ingress / ALB --"
  echo "+ kubectl delete ingress ridenow -n ridenow --ignore-not-found"
  echo "+ wait until load balancer ridenow-${ENV}-alb is gone (stop on timeout)"
  if [[ ${APPLY} -eq 1 ]]; then
    kubectl delete ingress ridenow -n ridenow --ignore-not-found \
      || echo "   kubectl delete ingress failed (cluster gone?); checking the ALB directly."
    if ! wait_alb_gone "ridenow-${ENV}-alb"; then
      echo "ALB did not disappear. Stopping; no stack was deleted." >&2
      exit 1
    fi
  fi
  echo
  # 2. In-cluster and hand-created resources.
  echo "-- cleanup-cluster.sh --"
  echo "+ ${SCRIPT_DIR}/cleanup-cluster.sh ${ENV} --apply"
  if [[ ${APPLY} -eq 1 ]]; then
    (cd "${SCRIPT_DIR}" && echo "${ENV}" | ./cleanup-cluster.sh "${ENV}" --apply) \
      || echo "   cleanup-cluster.sh reported errors (best-effort); continuing."
  fi
  echo
  # 3. Snapshot every RDS instance of stack 04 before deleting it.
  echo "-- RDS snapshots (stack ridenow-${ENV}-04-data) --"
  echo "+ snapshot_instances teardown <each AWS::RDS::DBInstance of 04-data>; wait until available"
  if [[ ${APPLY} -eq 1 ]]; then
    local data_stack="ridenow-${ENV}-04-data" ids status
    status="$(sl_stack_status "${data_stack}")"
    if [[ "${status}" != "NONE" ]]; then
      if ! ids="$(aws cloudformation list-stack-resources --region "${AWS_REGION}" --stack-name "${data_stack}" \
            --query "StackResourceSummaries[?ResourceType=='AWS::RDS::DBInstance'].PhysicalResourceId" \
            --output text | tr -d '\r')"; then
        echo "Cannot list the RDS instances of ${data_stack}. Stopping; nothing deleted." >&2
        exit 1
      fi
      local -a instances=()
      read -r -a instances <<< "${ids//$'\t'/ }"
      if [[ ${#instances[@]} -eq 0 ]]; then
        echo "No RDS instance found in ${data_stack}. Stopping; nothing deleted." >&2
        exit 1
      fi
      if ! snaps="$(snapshot_instances teardown "${instances[@]}")"; then
        echo "ERROR: snapshot failed. The RDS instances and all stacks are kept." >&2
        exit 1
      fi
      echo "   snapshots available:"
      echo "${snaps}" | sed 's/^/     /'
    else
      echo "   ${data_stack} does not exist; nothing to snapshot."
    fi
  fi
  echo
  # 4. Delete the Changed_Stacks.
  for layer in "${LOW_COST_LAYERS[@]}"; do
    delete_layer "${layer}"
  done
  # 5. --all: also the unchanged stacks, after typing the environment name.
  if [[ ${ALL} -eq 1 ]]; then
    if [[ ${APPLY} -eq 1 ]]; then
      read -r -p "--all also DELETES 08-frontend (CloudFront URL), 03-ecr, 01-iam. Type '${ENV}' to confirm: " confirm
      if [[ "${confirm}" != "${ENV}" ]]; then
        echo "Aborted. The Changed_Stacks are already deleted; 01, 03, 08 are kept." >&2
        exit 1
      fi
    fi
    for layer in "${ALL_LAYERS[@]}"; do
      delete_layer "${layer}"
    done
  fi
}
if [[ "${PROFILE}" == "low-cost" ]]; then
  low_cost_teardown
  LAYERS=()
fi
for layer in "${LAYERS[@]}"; do
  stack_name="ridenow-${ENV}-${layer}"
  echo "-- ${stack_name} --"
  if [[ "${layer}" == "08-frontend" ]]; then
    empty_frontend_bucket
  fi
  echo "+ aws cloudformation delete-stack --stack-name ${stack_name}"
  if [[ ${APPLY} -eq 1 ]]; then
    aws cloudformation delete-stack --region "${AWS_REGION}" --stack-name "${stack_name}"
    aws cloudformation wait stack-delete-complete --region "${AWS_REGION}" --stack-name "${stack_name}" || true
  fi
  echo
done

echo "Done (${ENV})."
if [[ ${APPLY} -eq 0 ]]; then
  echo "This was a DRY RUN. Re-run with --apply to delete for real."
fi
