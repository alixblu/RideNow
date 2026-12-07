#!/usr/bin/env bash
#
# switch-to-low-cost.sh - move a deployed prod environment to the low-cost topology
# by deleting and redeploying ONLY the changed stacks. 01-iam, 03-ecr and 08-frontend
# are never deleted (the CloudFront URL stays); 08-frontend gets one in-place
# update of AlbDnsName.
#
# SAFETY: read-only by default. Without --apply the script prints the plan and the
# current state and changes nothing. With --apply it first requires typing the
# environment name.
#
# Usage:
#   ./scripts/switch-to-low-cost.sh [prod] --params ../params/low-cost.json
#   ./scripts/switch-to-low-cost.sh [prod] --params ../params/low-cost.json --apply \
#       --image-tag <tag> [--backup-bucket <name>] [--wait-alb-minutes N]
#
# State: .tmp/switch-state-<env>.json (copied to the backup bucket after each phase).
# A re-run with --apply resumes and skips completed steps. A state file written for
# another profile file is refused.
#
# Optional env: EXPECTED_AWS_ACCOUNT_ID (fail when the caller account differs).
#
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IAC_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV=""
APPLY=0
PARAMS=""
BACKUP_BUCKET=""
WAIT_ALB_MINUTES=15
IMAGE_TAG="${IMAGE_TAG:-}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --params)
      [[ $# -ge 2 ]] || { echo "--params needs a file" >&2; exit 1; }
      PARAMS="$2"; shift 2 ;;
    --backup-bucket)
      [[ $# -ge 2 ]] || { echo "--backup-bucket needs a name" >&2; exit 1; }
      BACKUP_BUCKET="$2"; shift 2 ;;
    --image-tag)
      [[ $# -ge 2 ]] || { echo "--image-tag needs a tag" >&2; exit 1; }
      IMAGE_TAG="$2"; shift 2 ;;
    --wait-alb-minutes)
      [[ $# -ge 2 && "$2" =~ ^[0-9]+$ ]] || { echo "--wait-alb-minutes needs a number" >&2; exit 1; }
      WAIT_ALB_MINUTES="$2"; shift 2 ;;
    -*) echo "Unknown option: $1" >&2; exit 1 ;;
    *)
      [[ -z "${ENV}" ]] || { echo "Unexpected argument: $1" >&2; exit 1; }
      ENV="$1"; shift ;;
  esac
done
ENV="${ENV:-prod}"
[[ "${ENV}" == "prod" ]] || { echo "Usage: $0 [prod] --params <file> [--apply] [--backup-bucket <name>] [--image-tag <tag>] [--wait-alb-minutes N]" >&2; exit 1; }
[[ -n "${PARAMS}" ]] || { echo "--params <file> is required (use params/low-cost.json)" >&2; exit 1; }
[[ -f "${PARAMS}" ]] || { echo "Params file not found: ${PARAMS}" >&2; exit 1; }
[[ ${APPLY} -eq 0 || -n "${IMAGE_TAG}" ]] || { echo "--image-tag <tag> (or IMAGE_TAG) is required with --apply: the services are redeployed with it" >&2; exit 1; }
PROFILE="$(jq -r '.profile // "prod"' "${PARAMS}")"
[[ "${PROFILE}" == "low-cost" ]] || { echo "${PARAMS} has profile '${PROFILE}'; the switch needs a low-cost profile file." >&2; exit 1; }

AWS_REGION="${AWS_REGION:-ap-southeast-1}"
export AWS_REGION
# shellcheck source=lib/switch-lib.sh
source "${SCRIPT_DIR}/lib/switch-lib.sh"

# ---- constants (Requirements 12.1, 12.3, 12.4) -------------------------------
DELETE_ORDER=(09-observability 07-eks-addons 06-eks-cluster 05-messaging 04-data 02-network)
REDEPLOY_ORDER=(02-network 04-data 05-messaging 06-eks-cluster 07-eks-addons 09-observability)
UNTOUCHED=(01-iam 03-ecr 08-frontend)
OLD_DB_SERVICES=(user driver trip payment matching notification)
CLUSTER="ridenow-${ENV}"
stack_of() { echo "ridenow-${ENV}-$1"; }

# ---- failure handling (Requirement 12.12) ------------------------------------
STEP="startup"
fail() {
  echo "" >&2
  echo "SWITCH FAILED at: ${STEP}" >&2
  echo "   reason: $*" >&2
  echo "   Later steps were not run. State is saved; fix the cause and re-run the same command to resume." >&2
  exit 1
}
trap 'rc=$?; [[ ${rc} -ne 0 ]] && { echo "SWITCH FAILED at: ${STEP} (command exited ${rc}); later steps were not run." >&2; }' ERR

# ---- helpers -----------------------------------------------------------------
stack_output() { # <layer> <OutputKey>
  aws cloudformation describe-stacks --region "${AWS_REGION}" --stack-name "$(stack_of "$1")" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue | [0]" --output text 2>/dev/null | sed 's/^None$//'
}
stack_param() { # <layer> <ParameterKey>
  aws cloudformation describe-stacks --region "${AWS_REGION}" --stack-name "$(stack_of "$1")" \
    --query "Stacks[0].Parameters[?ParameterKey=='$2'].ParameterValue | [0]" --output text 2>/dev/null | sed 's/^None$//'
}
is_complete() { case "$1" in CREATE_COMPLETE|UPDATE_COMPLETE|UPDATE_ROLLBACK_COMPLETE) return 0 ;; *) return 1 ;; esac; }
state_get() { sl_state_get "${ENV}" "$1"; }
state_set() { sl_state_set "${ENV}" "$@"; }
state_has() { sl_state_has "${ENV}" "$1"; }
# push_state: copy the state file to the backup bucket (after each phase).
push_state() {
  [[ -n "${BACKUP_BUCKET}" ]] || return 0
  aws s3 cp "$(sl_state_file "${ENV}")" "s3://${BACKUP_BUCKET}/switch-state/switch-state-${ENV}.json" \
    --region "${AWS_REGION}" --only-show-errors || fail "cannot copy state file to s3://${BACKUP_BUCKET}"
}

# ---- dry run (read-only) -----------------------------------------------------
print_plan() {
  echo "Environment: ${ENV}   Profile file: ${PARAMS}"
  echo "Stacks to delete (in order):   ${DELETE_ORDER[*]}"
  echo "Stacks left untouched:         ${UNTOUCHED[*]}"
  echo "Stacks to redeploy (in order): ${REDEPLOY_ORDER[*]}"
  echo "In-place update on 08-frontend: AlbDnsName only"
}
print_current_state() {
  local layer topo state_file backup
  echo "Current state:"
  for layer in "${UNTOUCHED[@]}" "${DELETE_ORDER[@]}"; do
    echo "   ${layer}: $(sl_stack_status "$(stack_of "${layer}")")"
  done
  if sl_stack_exists "$(stack_of 04-data)"; then
    topo="$(stack_param 04-data DbTopology)"; topo="${topo:-per-service}"
    echo "   04-data topology: ${topo}"
  fi
  state_file="$(sl_state_file "${ENV}")"
  if [[ -f "${state_file}" ]]; then
    backup="$(jq -r 'if .backup.verified then "verified" else "not verified" end' "${state_file}")"
    echo "   state file: ${state_file} (profile $(jq -r .profileFile "${state_file}"), backup ${backup})"
  else
    echo "   state file: none (backup not taken)"
  fi
}

# ---- Phase 0: preflight ------------------------------------------------------
ACCOUNT_ID=""
preflight() {
  local layer status started state_file ctx dist_id dist_dom bucket count tags repo
  STEP="preflight: stacks"
  for layer in "${UNTOUCHED[@]}"; do
    status="$(sl_stack_status "$(stack_of "${layer}")")"
    is_complete "${status}" || { sl_report_failed_stack "$(stack_of "${layer}")"; fail "unchanged stack ${layer} is '${status}', expected a complete status"; }
  done
  for layer in "${DELETE_ORDER[@]}"; do
    status="$(sl_stack_status "$(stack_of "${layer}")")"
    if [[ "${status}" != "NONE" ]] && ! is_complete "${status}"; then
      sl_report_failed_stack "$(stack_of "${layer}")"
      fail "stack ${layer} is '${status}'; fix or delete it first"
    fi
  done

  STEP="preflight: AWS account and kubectl"
  ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" || fail "aws sts get-caller-identity failed"
  if [[ -n "${EXPECTED_AWS_ACCOUNT_ID:-}" && "${EXPECTED_AWS_ACCOUNT_ID}" != "${ACCOUNT_ID}" ]]; then
    fail "AWS account is ${ACCOUNT_ID}, expected ${EXPECTED_AWS_ACCOUNT_ID}"
  fi
  # The cluster only exists before the delete phase; a resumed run past it has no old cluster.
  if sl_stack_exists "$(stack_of 06-eks-cluster)" && [[ "$(sl_stack_target_state "$(stack_of 06-eks-cluster)" "$(state_get .startedAt)")" != "RECREATED" ]]; then
    ctx="$(kubectl config current-context 2>/dev/null)" || fail "kubectl has no current context (run: aws eks update-kubeconfig --name ${CLUSTER})"
    [[ "${ctx}" == *"${CLUSTER}"* && "${ctx}" == *"${ACCOUNT_ID}"* ]] \
      || fail "kubectl context '${ctx}' is not cluster ${CLUSTER} in account ${ACCOUNT_ID}"
  fi

  STEP="preflight: record unchanged stacks and frontend"
  if [[ -z "$(state_get '.frontend.distributionId')" ]]; then
    dist_id="$(stack_output 08-frontend DistributionId)"; dist_dom="$(stack_output 08-frontend DistributionDomain)"
    [[ -n "${dist_id}" && -n "${dist_dom}" ]] || fail "08-frontend has no DistributionId or DistributionDomain output"
    state_set '.frontend = {distributionId: $i, distributionDomain: $d}' --arg i "${dist_id}" --arg d "${dist_dom}"
    for layer in "${UNTOUCHED[@]}"; do
      state_set '.untouched[$l] = {stackId: $id, created: $c, status: $s}' --arg l "${layer}" \
        --arg id "$(sl_stack_id "$(stack_of "${layer}")")" \
        --arg c "$(sl_stack_creation_time "$(stack_of "${layer}")")" \
        --arg s "$(sl_stack_status "$(stack_of "${layer}")")"
    done
    bucket="$(stack_output 08-frontend BucketName)"
    count="$(aws s3 ls "s3://${bucket}" --recursive --region "${AWS_REGION}" | wc -l | tr -d ' ')"
    tags="{}"
    for repo in $(aws ecr describe-repositories --region "${AWS_REGION}" --query "repositories[?starts_with(repositoryName,'ridenow/')].repositoryName" --output text); do
      tags="$(jq -c --arg r "${repo}" --argjson t "$(aws ecr list-images --region "${AWS_REGION}" --repository-name "${repo}" \
        --query 'imageIds[?imageTag!=`null`].imageTag' --output json)" '. + {($r): ($t | sort)}' <<<"${tags}")"
    done
    state_set '.frontendBucket = {name: $b, objectCount: ($n | tonumber)} | .ecrTags = $t' \
      --arg b "${bucket}" --arg n "${count}" --argjson t "${tags}"
  fi

  STEP="preflight: backup bucket"
  create_backup_bucket

  STEP="preflight: pg_dump client version"
  check_pg_dump_version
}

create_backup_bucket() {
  local owner
  if aws s3api head-bucket --bucket "${BACKUP_BUCKET}" --region "${AWS_REGION}" --expected-bucket-owner "${ACCOUNT_ID}" 2>/dev/null; then
    :
  elif aws s3api head-bucket --bucket "${BACKUP_BUCKET}" --region "${AWS_REGION}" 2>/dev/null; then
    fail "bucket ${BACKUP_BUCKET} exists but is not owned by account ${ACCOUNT_ID}"
  else
    echo "   creating backup bucket ${BACKUP_BUCKET} (outside every stack)"
    if [[ "${AWS_REGION}" == "us-east-1" ]]; then
      aws s3api create-bucket --bucket "${BACKUP_BUCKET}" --region "${AWS_REGION}" >/dev/null
    else
      aws s3api create-bucket --bucket "${BACKUP_BUCKET}" --region "${AWS_REGION}" \
        --create-bucket-configuration "LocationConstraint=${AWS_REGION}" >/dev/null
    fi || fail "cannot create bucket ${BACKUP_BUCKET}"
  fi
  # Idempotent: (re)apply the required settings, whether the bucket is new or existing.
  aws s3api put-bucket-versioning --bucket "${BACKUP_BUCKET}" --region "${AWS_REGION}" \
    --versioning-configuration Status=Enabled || fail "cannot enable versioning on ${BACKUP_BUCKET}"
  aws s3api put-bucket-encryption --bucket "${BACKUP_BUCKET}" --region "${AWS_REGION}" \
    --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' \
    || fail "cannot enable default encryption on ${BACKUP_BUCKET}"
  aws s3api put-public-access-block --bucket "${BACKUP_BUCKET}" --region "${AWS_REGION}" \
    --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true \
    || fail "cannot block public access on ${BACKUP_BUCKET}"
  state_set '.backup.bucket = $b' --arg b "${BACKUP_BUCKET}"
}

# The pg_dump client is the postgres image in 13-db-tools.yaml; it must not be older
# than any old server. Only runs while the old per-service instances exist.
check_pg_dump_version() {
  local client inst server
  client="$(grep -oE 'postgres:[0-9]+' "${IAC_DIR}/k8s/13-db-tools.yaml" | head -n1 | cut -d: -f2)"
  [[ -n "${client}" ]] || fail "cannot read the postgres image version from iac/k8s/13-db-tools.yaml"
  sl_stack_exists "$(stack_of 04-data)" || { echo "   04-data absent: pg_dump version check skipped"; return 0; }
  [[ "$(stack_param 04-data DbTopology)" != "shared" ]] || { echo "   04-data already shared: pg_dump version check skipped"; return 0; }
  for inst in "${OLD_DB_SERVICES[@]}"; do
    server="$(aws rds describe-db-instances --region "${AWS_REGION}" --db-instance-identifier "ridenow-${ENV}-${inst}-db" \
      --query 'DBInstances[0].EngineVersion' --output text 2>/dev/null | cut -d. -f1)" || server=""
    [[ -n "${server}" && "${server}" != "None" ]] || fail "cannot read engine version of ridenow-${ENV}-${inst}-db"
    (( client >= server )) || fail "pg_dump client is ${client}, older than server ${server} of ridenow-${ENV}-${inst}-db"
  done
  echo "   pg_dump client ${client} is not older than any old server"
}

# ---- phases (4.2 to 4.5 fill these in) ---------------------------------------
# ---- Phase 1: backup (Requirements 11.1, 11.2, 11.4-11.6, 13.3-13.5, 13.9) -----
# Runs only while 04-data exists with the per-service topology. Any failure restores the
# recorded replica counts and HPAs, deletes db-tools and returns non-zero; no stack is
# touched and the old instances keep running. Snapshots already taken are kept.
APP_SERVICES=(user-service driver-service trip-service payment-service matching-service notification-worker realtime-gateway)
K8S_NS="ridenow"
P1_DIR=""
P1_VERIFY_DIR=""
p1_hpa_file() { echo "${IAC_DIR}/../.tmp/switch-hpa-${ENV}.json"; }
# p1_remote <svc> <command>: run a command in db-tools with the service's PG* variables set.
# stdin is passed through to the remote command.
p1_remote() {
  local svc="$1" cmd="$2" u
  u="$(tr 'a-z' 'A-Z' <<<"${svc}")"
  kubectl -n "${K8S_NS}" exec -i db-tools -- sh -c "export PGPASSWORD=\"\$${u}_DB_PASSWORD\" PGHOST=\"\$${u}_DB_HOST\" PGUSER=\"\$${u}_DB_USER\" PGDATABASE=${svc}_service PGCONNECT_TIMEOUT=15; ${cmd}"
}
# Copies a local dump into the db-tools pod and checks its size there, so pg_restore
# reads a complete file. Streaming through `kubectl exec -i` stdin can deliver 0 bytes.
p1_push_dump() {
  local local_file="$1" remote_file="$2" want got
  want="$(wc -c < "${local_file}" | tr -d ' ')"
  kubectl -n "${K8S_NS}" cp "${local_file}" "db-tools:${remote_file}" < /dev/null >&2 || return 1
  got="$(kubectl -n "${K8S_NS}" exec db-tools -- sh -c "wc -c < '${remote_file}'" < /dev/null | tr -d ' \r')" || return 1
  [[ "${got}" == "${want}" ]] || { echo "   copy of ${local_file} into db-tools has ${got} bytes, expected ${want}" >&2; return 1; }
}
p1_restore_workloads() {
  local svc n hpa
  echo "   restoring replica counts and HPAs" >&2
  for svc in "${APP_SERVICES[@]}"; do
    n="$(state_get ".replicas[\"${svc}\"]")"
    [[ -n "${n}" ]] || continue
    kubectl -n "${K8S_NS}" scale deployment "${svc}" --replicas="${n}" >&2 || echo "   WARNING: could not scale ${svc} back to ${n}" >&2
  done
  hpa="$(p1_hpa_file)"
  if [[ -s "${hpa}" ]] && [[ "$(jq '.items | length' "${hpa}")" -gt 0 ]]; then
    kubectl apply -f "${hpa}" >&2 || echo "   WARNING: could not re-apply HPAs from ${hpa}" >&2
  fi
  kubectl -n "${K8S_NS}" delete pod db-tools --ignore-not-found --wait=false >&2 || true
  [[ -z "${P1_VERIFY_DIR}" ]] || rm -rf "${P1_VERIFY_DIR}"
}
p1_scale_down() {
  local svc n hpa deadline cur
  STEP="phase1_backup: record replicas and stop services"
  for svc in "${APP_SERVICES[@]}"; do
    n="$(kubectl -n "${K8S_NS}" get deployment "${svc}" -o jsonpath='{.spec.replicas}' 2>/dev/null)" || { echo "   deployment ${svc} not found, skipped"; continue; }
    # keep a value recorded by an interrupted earlier run unless the deployment is running now
    if [[ -z "$(state_get ".replicas[\"${svc}\"]")" || "${n:-0}" -gt 0 ]]; then
      state_set '.replicas[$s] = ($n | tonumber)' --arg s "${svc}" --arg n "${n:-0}" || return 1
    fi
  done
  hpa="$(p1_hpa_file)"; mkdir -p "$(dirname "${hpa}")"
  if [[ ! -s "${hpa}" ]] || [[ "$(kubectl -n "${K8S_NS}" get hpa -o json | jq '.items | length')" -gt 0 ]]; then
    kubectl -n "${K8S_NS}" get hpa -o json | jq '{apiVersion: "v1", kind: "List", items: [.items[] | del(.status, .metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp, .metadata.managedFields, .metadata.selfLink)]}' > "${hpa}" || return 1
  fi
  kubectl -n "${K8S_NS}" delete hpa --all --ignore-not-found || return 1
  for svc in "${APP_SERVICES[@]}"; do
    kubectl -n "${K8S_NS}" get deployment "${svc}" >/dev/null 2>&1 || continue
    kubectl -n "${K8S_NS}" scale deployment "${svc}" --replicas=0 || return 1
  done
  deadline=$(( $(date +%s) + 300 ))
  for svc in "${APP_SERVICES[@]}"; do
    kubectl -n "${K8S_NS}" get deployment "${svc}" >/dev/null 2>&1 || continue
    while :; do
      cur="$(kubectl -n "${K8S_NS}" get deployment "${svc}" -o jsonpath='{.status.replicas}' 2>/dev/null)"
      [[ -z "${cur}" || "${cur}" == "0" ]] && break
      if (( $(date +%s) >= deadline )); then echo "   ${svc} still has ${cur} pods after 5 minutes" >&2; return 1; fi
      sleep 5
    done
  done
}
p1_snapshots() {
  local -a instances=() ids=()
  local svc out id
  STEP="phase1_backup: final snapshots of the six old instances"
  for svc in "${OLD_DB_SERVICES[@]}"; do instances+=("ridenow-${ENV}-${svc}-db"); done
  out="$(snapshot_instances premigrate "${instances[@]}")" || return 1
  while IFS= read -r id; do [[ -n "${id}" ]] && ids+=("${id}"); done <<<"${out}"
  [[ ${#ids[@]} -eq ${#instances[@]} ]] || { echo "   expected ${#instances[@]} snapshots, got ${#ids[@]}" >&2; return 1; }
  for id in "${ids[@]}"; do
    state_set '.snapshots += [$i]' --arg i "${id}" || return 1
  done
  P1_SNAPSHOTS_JSON="$(printf '%s\n' "${ids[@]}" | jq -R . | jq -sc .)"
}
p1_start_tools() {
  local svc u ep rendered
  STEP="phase1_backup: apply db-tools"
  rendered="$(cat "${IAC_DIR}/k8s/13-db-tools.yaml")"
  for svc in "${OLD_DB_SERVICES[@]}"; do
    u="$(tr 'a-z' 'A-Z' <<<"${svc}")"
    ep="$(aws rds describe-db-instances --region "${AWS_REGION}" --db-instance-identifier "ridenow-${ENV}-${svc}-db" \
      --query 'DBInstances[0].Endpoint.Address' --output text)" || return 1
    [[ -n "${ep}" && "${ep}" != "None" ]] || { echo "   no endpoint for ridenow-${ENV}-${svc}-db" >&2; return 1; }
    rendered="${rendered//<${u}_DB_ENDPOINT>/${ep}}"
  done
  if grep -v '^#' <<<"${rendered}" | grep -q '<[A-Z_]*_DB_ENDPOINT>'; then echo "   db-tools still has unfilled endpoint placeholders" >&2; return 1; fi
  kubectl -n "${K8S_NS}" delete pod db-tools --ignore-not-found --wait=true || return 1
  kubectl apply -f - <<<"${rendered}" || return 1
  kubectl -n "${K8S_NS}" wait --for=condition=Ready pod/db-tools --timeout=300s || return 1
}
p1_dump_all() {
  local svc f sql
  P1_DIR="${IAC_DIR}/../.tmp/migration-backup/${P1_TS}"
  mkdir -p "${P1_DIR}" || return 1
  P1_VERSIONS="{}"
  for svc in "${OLD_DB_SERVICES[@]}"; do
    STEP="phase1_backup: dump ${svc}"
    echo "   ${svc}: pg_dump"
    p1_remote "${svc}" "pg_dump --format=custom --no-owner --no-acl" < /dev/null > "${P1_DIR}/${svc}.dump" || return 1
    [[ -s "${P1_DIR}/${svc}.dump" ]] || { echo "   ${svc}.dump is empty" >&2; return 1; }
    STEP="phase1_backup: row counts of ${svc}"
    sql="select format('%I.%I', schemaname, tablename) || E'\t' || (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', schemaname, tablename), false, true, '')))[1]::text from pg_tables where schemaname not in ('pg_catalog', 'information_schema') order by 1;"
    p1_remote "${svc}" "psql -X -A -t -v ON_ERROR_STOP=1" <<<"${sql}" > "${P1_DIR}/${svc}.counts.tsv" || return 1
    STEP="phase1_backup: extensions of ${svc}"
    p1_remote "${svc}" "psql -X -A -t -v ON_ERROR_STOP=1" <<<"select extname from pg_extension where extname <> 'plpgsql' order by 1;" > "${P1_DIR}/${svc}.extensions.txt" || return 1
    f="$(p1_remote "${svc}" "psql -X -A -t -v ON_ERROR_STOP=1" <<<"select current_setting('server_version');")" || return 1
    P1_VERSIONS="$(jq -c --arg s "${svc}" --arg v "${f//[$'\r\n ']/}" '. + {($s): $v}' <<<"${P1_VERSIONS}")"
  done
}
p1_manifest() {
  local svc kind file path entries="[]"
  STEP="phase1_backup: write manifest"
  for svc in "${OLD_DB_SERVICES[@]}"; do
    for kind in dump counts.tsv extensions.txt; do
      file="${svc}.${kind}"; path="${P1_DIR}/${file}"
      entries="$(jq -c --arg s "${svc}" --arg f "${file}" --argjson z "$(wc -c < "${path}" | tr -d ' ')" \
        --arg h "$(sha256sum "${path}" | cut -d' ' -f1)" --arg v "$(jq -r --arg s "${svc}" '.[$s]' <<<"${P1_VERSIONS}")" \
        '. + [{service: $s, file: $f, size: $z, sha256: $h, serverVersion: $v}]' <<<"${entries}")" || return 1
    done
  done
  jq -n --arg t "${P1_TS}" --argjson e "${entries}" --argjson s "${P1_SNAPSHOTS_JSON}" \
    '{timestamp: $t, snapshots: $s, files: $e}' > "${P1_DIR}/manifest.json"
}
p1_upload_and_verify() {
  local dest="s3://${BACKUP_BUCKET}/switch/${P1_TS}" file want got svc
  STEP="phase1_backup: upload to ${dest}"
  aws s3 cp "${P1_DIR}" "${dest}/" --recursive --region "${AWS_REGION}" --only-show-errors || return 1
  STEP="phase1_backup: read back from ${dest}"
  P1_VERIFY_DIR="$(mktemp -d "${IAC_DIR}/../.tmp/switch-verify.XXXXXX")" || return 1
  aws s3 cp "${dest}/" "${P1_VERIFY_DIR}/" --recursive --region "${AWS_REGION}" --only-show-errors || return 1
  while IFS=$'\t' read -r file want; do
    [[ -f "${P1_VERIFY_DIR}/${file}" ]] || { echo "   ${file} missing after read-back" >&2; return 1; }
    got="$(sha256sum "${P1_VERIFY_DIR}/${file}" | cut -d' ' -f1)"
    [[ "${got}" == "${want}" ]] || { echo "   sha256 mismatch for ${file}: manifest ${want}, read back ${got}" >&2; return 1; }
  done < <(jq -r '.files[] | [.file, .sha256] | @tsv' "${P1_VERIFY_DIR}/manifest.json")
  for svc in "${OLD_DB_SERVICES[@]}"; do
    STEP="phase1_backup: pg_restore --list ${svc}"
    p1_push_dump "${P1_VERIFY_DIR}/${svc}.dump" "/tmp/${svc}.verify.dump" || return 1
    p1_remote "${svc}" "pg_restore --list /tmp/${svc}.verify.dump > /dev/null && rm -f /tmp/${svc}.verify.dump" < /dev/null || return 1
  done
  rm -rf "${P1_VERIFY_DIR}"; P1_VERIFY_DIR=""
  state_set '.backup.prefix = $p | .backup.localDir = $d' --arg p "switch/${P1_TS}" --arg d "${P1_DIR}" || return 1
}
p1_steps() {
  p1_scale_down || return 1
  p1_snapshots || return 1
  p1_start_tools || return 1
  p1_dump_all || return 1
  p1_manifest || return 1
  p1_upload_and_verify || return 1
}
phase1_backup() {
  P1_TS="$(date -u +%Y%m%dT%H%M%SZ)"
  P1_SNAPSHOTS_JSON="[]"
  if ! sl_stack_exists "$(stack_of 04-data)" || [[ "$(stack_param 04-data DbTopology)" == "shared" ]]; then
    echo "   04-data is absent or already shared: nothing to back up"
    return 0
  fi
  # set -e is off inside this call (run_phase uses ||), so every step checks its own status.
  if ! p1_steps; then
    echo "   backup failed at: ${STEP}. No stack was deleted; old instances keep running." >&2
    p1_restore_workloads
    return 1
  fi
  state_set '.backup.verified = true' || return 1
  echo "   backup verified: s3://${BACKUP_BUCKET}/switch/${P1_TS}/"
}
# ---- Phase 2: delete (Requirements 7.3, 12.3, 12.5, 12.6, 12.12, 13.1, 13.2, 13.4, 13.5) -----
# Never touches 01-iam, 03-ecr or 08-frontend: only names from DELETE_ORDER reach delete-stack.
p2_cp_done() { state_has ".checkpoints.${1} == true"; }
p2_delete_stack() { # <layer>: delete one Changed_Stack and wait; skip when already in target state
  local layer="$1" name tstate
  case " ${DELETE_ORDER[*]} " in *" ${layer} "*) ;; *) echo "   refusing to delete ${layer}: not a Changed_Stack" >&2; return 1 ;; esac
  name="$(stack_of "${layer}")"
  STEP="phase2_delete: delete ${layer}"
  tstate="$(sl_stack_target_state "${name}" "$(state_get .startedAt)")"
  case "${tstate}" in
    ABSENT|RECREATED) echo "   ${layer}: already deleted, skipping"; return 0 ;;
  esac
  if [[ "${tstate}" == "IN_PROGRESS" ]]; then
    echo "   ${layer}: operation in progress, waiting"
  else
    echo "   deleting ${name}"
    aws cloudformation delete-stack --region "${AWS_REGION}" --stack-name "${name}" || { echo "   delete-stack ${name} failed" >&2; return 1; }
  fi
  if ! aws cloudformation wait stack-delete-complete --region "${AWS_REGION}" --stack-name "${name}"; then
    sl_report_failed_stack "${name}"
    return 1
  fi
  state_set '.checkpoints.deleted += [$s]' --arg s "${layer}" || return 1
}
p2_queue_counts() { # print message counts of the three queues and three DLQs
  local q url attrs
  echo "   messages in the queues of $(stack_of 05-messaging) (discarded with the stack):"
  for q in notifications matching payment notifications-dlq matching-dlq payment-dlq; do
    url="$(aws sqs get-queue-url --region "${AWS_REGION}" --queue-name "ridenow-${ENV}-${q}" --query QueueUrl --output text 2>/dev/null)" || url=""
    if [[ -z "${url}" || "${url}" == "None" ]]; then
      echo "     ridenow-${ENV}-${q}: not found"
      continue
    fi
    attrs="$(aws sqs get-queue-attributes --region "${AWS_REGION}" --queue-url "${url}" --attribute-names All --output json)" || { echo "   cannot read attributes of ridenow-${ENV}-${q}" >&2; return 1; }
    jq -r --arg q "ridenow-${ENV}-${q}" '.Attributes | "     \($q): visible=\(.ApproximateNumberOfMessages // "?") in-flight=\(.ApproximateNumberOfMessagesNotVisible // "?") delayed=\(.ApproximateNumberOfMessagesDelayed // "?")"' <<<"${attrs}"
  done
}
p2_check_before_04() {
  local snap status n=0
  STEP="phase2_delete: check backup and snapshots before 04-data"
  state_has '.backup.verified == true' || { echo "   backupVerified is not set in the state file; 04-data is not deleted" >&2; return 1; }
  while IFS= read -r snap; do
    [[ -n "${snap}" ]] || continue
    n=$((n + 1))
    status="$(aws rds describe-db-snapshots --region "${AWS_REGION}" --db-snapshot-identifier "${snap}" --query 'DBSnapshots[0].Status' --output text 2>/dev/null)" || status=""
    [[ "${status}" == "available" ]] || { echo "   snapshot ${snap} is '${status:-missing}', not available; 04-data is not deleted" >&2; return 1; }
  done < <(jq -r '.snapshots[]?' "$(sl_state_file "${ENV}")")
  [[ ${n} -gt 0 ]] || { echo "   the state file lists no snapshots; 04-data is not deleted" >&2; return 1; }
}
phase2_delete() {
  local started minutes layer ans arn
  started="$(state_get .startedAt)"
  minutes="$(state_get .waitAlbMinutes)"; minutes="${minutes:-${WAIT_ALB_MINUTES}}"
  if [[ -z "$(state_get .outage.start)" ]]; then
    state_set '.outage.start = $t' --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
  fi

  # 1. Ingress and ALB (the ALB holds ENIs that block 02-network). Stop before any stack delete.
  if ! p2_cp_done albGone; then
    STEP="phase2_delete: delete Ingress and wait for the ALB"
    if sl_stack_exists "$(stack_of 06-eks-cluster)" && ! sl_delete_step_done "$(stack_of 06-eks-cluster)" "${started}"; then
      kubectl delete -f "${IAC_DIR}/k8s/30-ingress.yaml" --ignore-not-found || { echo "   kubectl delete of the Ingress failed" >&2; return 1; }
    fi
    if ! wait_alb_gone "ridenow-${ENV}-alb" "${minutes}"; then
      arn="$(aws elbv2 describe-load-balancers --region "${AWS_REGION}" --names "ridenow-${ENV}-alb" --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null)" || arn=""
      echo "   ALB did not disappear within ${minutes} minutes: ${arn}. No stack was deleted." >&2
      return 1
    fi
    state_set '.checkpoints.albGone = true' || return 1
  fi

  # 2. In-cluster and hand-created resources.
  if ! p2_cp_done clusterCleaned; then
    STEP="phase2_delete: cleanup-cluster.sh"
    if sl_stack_exists "$(stack_of 06-eks-cluster)" && ! sl_delete_step_done "$(stack_of 06-eks-cluster)" "${started}"; then
      (cd "${SCRIPT_DIR}" && echo "${ENV}" | ./cleanup-cluster.sh "${ENV}" --apply) || { echo "   cleanup-cluster.sh failed" >&2; return 1; }
    fi
    state_set '.checkpoints.clusterCleaned = true' || return 1
  fi

  # 3. 09, 07, 06 in order.
  for layer in 09-observability 07-eks-addons 06-eks-cluster; do
    p2_delete_stack "${layer}" || return 1
  done

  # 4. The queues are discarded with 05: show counts and ask.
  if ! p2_cp_done queuesDiscardConfirmed; then
    STEP="phase2_delete: confirm queue discard"
    if ! sl_delete_step_done "$(stack_of 05-messaging)" "${started}"; then
      p2_queue_counts || return 1
      read -r -p "   These messages are discarded when 05-messaging is deleted. Type 'discard' to continue: " ans
      if [[ "${ans}" != "discard" ]]; then
        echo "   Not confirmed. State is saved; 05-messaging, 04-data and 02-network are untouched. Re-run to resume." >&2
        return 1
      fi
    fi
    state_set '.checkpoints.queuesDiscardConfirmed = true' || return 1
  fi

  # 5. 05, then 04 (only with a verified backup and available snapshots), then 02.
  p2_delete_stack 05-messaging || return 1
  if ! sl_delete_step_done "$(stack_of 04-data)" "${started}"; then
    p2_check_before_04 || return 1
  fi
  p2_delete_stack 04-data || return 1
  p2_delete_stack 02-network || return 1
  echo "   Changed_Stacks deleted; 01-iam, 03-ecr and 08-frontend untouched"
}
# ---- Phase 3: redeploy (Requirements 4.3, 11.1, 11.2a, 11.3, 12.4, 12.8, 12.9, 12.12, 12.15, 13.6, 13.7) -----
# Order: stacks 02, 04, 05, 06, 07 -> prepare -> restore -> compare counts -> services ->
# 08-frontend origin update -> outageEnd -> 09. Every step has a checkpoint or a stack-state
# test, so a re-run skips what is done. No service starts before countsMatched is set.
P3_PARAMS=""
P3_DIR=""
P3_COUNT_SQL="select format('%I.%I', schemaname, tablename) || E'\t' || (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', schemaname, tablename), false, true, '')))[1]::text from pg_tables where schemaname not in ('pg_catalog', 'information_schema') order by 1;"
p3_cp_done() { state_has ".checkpoints.${1} == true"; }
p3_alb_arn() {
  aws elbv2 describe-load-balancers --region "${AWS_REGION}" --names "ridenow-${ENV}-alb" \
    --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null | sed 's/^None$//'
}
p3_export() { aws cloudformation list-exports --region "${AWS_REGION}" --query "Exports[?Name=='$1'].Value" --output text | sed 's/^None$//'; }

p3_deploy_stacks() {
  local layer name tstate started
  started="$(state_get .startedAt)"
  for layer in "${REDEPLOY_ORDER[@]:0:5}"; do
    name="$(stack_of "${layer}")"
    STEP="phase3_redeploy: deploy ${layer}"
    tstate="$(sl_stack_target_state "${name}" "${started}")"
    case "${tstate}" in
      RECREATED) echo "   ${layer}: already redeployed, skipping"; continue ;;
      OLD) echo "   ${layer}: still the pre-switch stack; phase 2 did not delete it" >&2; return 1 ;;
      FAILED|OTHER) sl_report_failed_stack "${name}"; echo "   ${layer} is in state ${tstate}" >&2; return 1 ;;
    esac
    "${SCRIPT_DIR}/deploy.sh" "${ENV}" --params "${P3_PARAMS}" --only "${layer}" --apply || {
      sl_report_failed_stack "${name}"; echo "   deploy of ${layer} failed" >&2; return 1; }
    sl_redeploy_step_done "${name}" "${started}" || { sl_report_failed_stack "${name}"; echo "   ${layer} is not complete after deploy" >&2; return 1; }
    state_set '.checkpoints.redeployed += [$s]' --arg s "${layer}" || return 1
  done
}

p3_prepare() {
  p3_cp_done prepared && { echo "   prepare phase already done, skipping"; return 0; }
  STEP="phase3_redeploy: deploy-and-test.sh --phase prepare"
  "${SCRIPT_DIR}/deploy-and-test.sh" "${ENV}" --tag "${IMAGE_TAG}" --params "${P3_PARAMS}" --phase prepare --skip-stacks --yes || return 1
  state_set '.checkpoints.prepared = true' || return 1
}

# p3_fetch_backup: make the local copy of the dumps present and equal to manifest.json.
p3_fetch_backup() {
  local prefix bucket dir ok=0 file want got
  STEP="phase3_redeploy: check the dumps against manifest.json"
  prefix="$(state_get .backup.prefix)"; bucket="$(state_get .backup.bucket)"; dir="$(state_get .backup.localDir)"
  [[ -n "${prefix}" && -n "${bucket}" ]] || { echo "   the state file has no backup prefix or bucket" >&2; return 1; }
  [[ -n "${dir}" ]] || dir="${IAC_DIR}/../.tmp/migration-backup/${prefix##*/}"
  P3_DIR="${dir}"
  p3_manifest_ok() {
    [[ -f "${P3_DIR}/manifest.json" ]] || return 1
    while IFS=$'\t' read -r file want; do
      [[ -f "${P3_DIR}/${file}" ]] || return 1
      got="$(sha256sum "${P3_DIR}/${file}" | cut -d' ' -f1)"
      [[ "${got}" == "${want}" ]] || return 1
    done < <(jq -r '.files[] | [.file, .sha256] | @tsv' "${P3_DIR}/manifest.json")
  }
  if ! p3_manifest_ok; then
    echo "   local dumps missing or different from the manifest; downloading s3://${bucket}/${prefix}/"
    mkdir -p "${P3_DIR}" || return 1
    aws s3 cp "s3://${bucket}/${prefix}/" "${P3_DIR}/" --recursive --region "${AWS_REGION}" --only-show-errors || return 1
    p3_manifest_ok || { echo "   dumps in ${P3_DIR} do not match manifest.json after download" >&2; return 1; }
  fi
  echo "   dumps in ${P3_DIR} match manifest.json"
}

p3_start_tools() {
  local svc u ep rendered
  STEP="phase3_redeploy: apply db-tools in the new cluster"
  aws eks update-kubeconfig --region "${AWS_REGION}" --name "${CLUSTER}" >/dev/null || return 1
  rendered="$(cat "${IAC_DIR}/k8s/13-db-tools.yaml")"
  for svc in "${OLD_DB_SERVICES[@]}"; do
    u="$(tr 'a-z' 'A-Z' <<<"${svc}")"
    ep="$(p3_export "ridenow-${ENV}-data-$(tr 'a-z' 'A-Z' <<<"${svc:0:1}")${svc:1}DbEndpoint")"
    [[ -n "${ep}" ]] || { echo "   no ${svc} DB endpoint export in 04-data" >&2; return 1; }
    rendered="${rendered//<${u}_DB_ENDPOINT>/${ep}}"
  done
  if grep -v '^#' <<<"${rendered}" | grep -q '<[A-Z_]*_DB_ENDPOINT>'; then echo "   db-tools still has unfilled endpoint placeholders" >&2; return 1; fi
  kubectl apply -f - <<<"${rendered}" || return 1
  kubectl -n "${K8S_NS}" wait --for=condition=Ready pod/db-tools --timeout=300s || return 1
}

p3_restore_all() {
  local svc n
  for svc in "${OLD_DB_SERVICES[@]}"; do
    state_has ".checkpoints.restored | index(\"${svc}\") != null" && { echo "   ${svc}: already restored, skipping"; continue; }
    STEP="phase3_restore: ${svc}"
    n="$(p1_remote "${svc}" "psql -X -A -t -v ON_ERROR_STOP=1" <<<"select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace where c.relkind in ('r','p') and n.nspname not in ('pg_catalog','information_schema') and not exists (select 1 from pg_depend d where d.objid = c.oid and d.deptype = 'e');")" || { echo "   cannot query the ${svc} database" >&2; return 1; }
    if [[ "${n//[$'\r\n ']/}" != "0" ]]; then
      echo "   RESTORE FAILED for service ${svc}: ${svc}_service already has tables (an earlier attempt stopped part way)." >&2
      echo "   Drop and recreate it as the admin, rerun the bootstrap Job, then re-run this command. The backup and snapshots are kept." >&2
      return 1
    fi
    echo "   ${svc}: pg_restore"
    if ! { p1_push_dump "${P3_DIR}/${svc}.dump" "/tmp/${svc}.restore.dump" \
        && p1_remote "${svc}" "pg_restore --no-owner --no-acl --exit-on-error -d \"\$PGDATABASE\" /tmp/${svc}.restore.dump" < /dev/null; }; then
      echo "   RESTORE FAILED for service ${svc}. Backup and snapshots are kept; no service was started." >&2
      return 1
    fi
    state_set '.checkpoints.restored += [$s]' --arg s "${svc}" || return 1
  done
}

p3_compare_counts() {
  local svc out rc=0 all=0 line
  printf '   %-13s %-40s %10s %10s  %s\n' SERVICE TABLE OLD NEW MATCH
  for svc in "${OLD_DB_SERVICES[@]}"; do
    STEP="phase3_counts: ${svc}"
    p1_remote "${svc}" "psql -X -A -t -v ON_ERROR_STOP=1" <<<"${P3_COUNT_SQL}" > "${P3_DIR}/${svc}.counts.new.tsv" || { echo "   cannot count rows of ${svc}" >&2; return 1; }
    out="$(awk -F'\t' -v svc="${svc}" '
      FILENAME == ARGV[1] { if (NF >= 2) o[$1] = $2; next }
      { if (NF >= 2) n[$1] = $2 }
      END {
        for (t in o) k[t] = 1
        for (t in n) k[t] = 1
        for (t in k) {
          ov = (t in o) ? o[t] : "MISSING"; nv = (t in n) ? n[t] : "MISSING"
          m = (ov == nv) ? "MATCH" : "DIFF"
          if (m == "DIFF") d++
          printf "   %-13s %-40s %10s %10s  %s\n", svc, t, ov, nv, m
        }
        exit (d > 0)
      }' <(tr -d '\r' < "${P3_DIR}/${svc}.counts.tsv") <(tr -d '\r' < "${P3_DIR}/${svc}.counts.new.tsv"))" || rc=1
    sort <<<"${out}"
    [[ ${rc} -eq 0 ]] || all=1
    rc=0
  done
  [[ ${all} -eq 0 ]]
}

p3_restore_and_compare() {
  p3_cp_done countsMatched && { echo "   restore and counts already done, skipping"; return 0; }
  p3_fetch_backup || return 1
  p3_start_tools || return 1
  p3_restore_all || return 1
  p3_compare_counts || { echo "   ROW COUNTS DIFFER. No service was started; backup and snapshots are kept." >&2; return 1; }
  state_set '.checkpoints.countsMatched = true' || return 1
  kubectl -n "${K8S_NS}" delete pod db-tools --ignore-not-found --wait=false >&2 || true
}

p3_start_services() {
  p3_cp_done servicesStarted && { echo "   services already started, skipping"; return 0; }
  p3_cp_done countsMatched || { echo "   countsMatched is not set; services are not started" >&2; return 1; }
  STEP="phase3_redeploy: deploy-and-test.sh --phase services"
  "${SCRIPT_DIR}/deploy-and-test.sh" "${ENV}" --tag "${IMAGE_TAG}" --params "${P3_PARAMS}" --phase services --skip-stacks --skip-api-test --yes || return 1
  state_set '.checkpoints.servicesStarted = true' || return 1
}

# p3_repoint_frontend <alb-dns>: change only AlbDnsName on 08-frontend, through a change set that change_set_is_safe accepts.
p3_repoint_frontend() {
  local host="$1" stack cs current params_args=() key status reason
  p3_cp_done albRepointed && { echo "   08-frontend already repointed, skipping"; return 0; }
  stack="$(stack_of 08-frontend)"
  STEP="phase3_redeploy: update ${stack} AlbDnsName"
  current="$(stack_param 08-frontend AlbDnsName)"
  if [[ "${current}" == "${host}" ]]; then
    state_set '.checkpoints.albRepointed = true' || return 1
    return 0
  fi
  while IFS= read -r key; do
    if [[ "${key}" == "AlbDnsName" ]]; then params_args+=("ParameterKey=AlbDnsName,ParameterValue=${host}")
    else params_args+=("ParameterKey=${key},UsePreviousValue=true"); fi
  done < <(aws cloudformation describe-stacks --region "${AWS_REGION}" --stack-name "${stack}" --query 'Stacks[0].Parameters[].ParameterKey' --output text | tr '\t' '\n')
  [[ ${#params_args[@]} -gt 0 ]] || { echo "   cannot read the parameters of ${stack}" >&2; return 1; }
  cs="ridenow-albrepoint-$(date +%s)"
  aws cloudformation create-change-set --region "${AWS_REGION}" --stack-name "${stack}" --change-set-name "${cs}" \
    --use-previous-template --capabilities CAPABILITY_NAMED_IAM --parameters "${params_args[@]}" >/dev/null || return 1
  aws cloudformation wait change-set-create-complete --region "${AWS_REGION}" --stack-name "${stack}" --change-set-name "${cs}" 2>/dev/null || {
    status="$(aws cloudformation describe-change-set --region "${AWS_REGION}" --stack-name "${stack}" --change-set-name "${cs}" --query '[Status,StatusReason]' --output text)"
    aws cloudformation delete-change-set --region "${AWS_REGION}" --stack-name "${stack}" --change-set-name "${cs}" >/dev/null 2>&1 || true
    if [[ "${status}" == *"didn't contain changes"* || "${status}" == *"No updates"* ]]; then
      state_set '.checkpoints.albRepointed = true' || return 1
      return 0
    fi
    echo "   change set ${cs} failed: ${status}" >&2
    return 1
  }
  if ! change_set_is_safe "${stack}" "${cs}"; then
    aws cloudformation delete-change-set --region "${AWS_REGION}" --stack-name "${stack}" --change-set-name "${cs}" >/dev/null 2>&1 || true
    echo "   change set ${cs} was rejected and deleted; ${stack} is unchanged. /api/* stays down until an operator acts." >&2
    return 1
  fi
  aws cloudformation execute-change-set --region "${AWS_REGION}" --stack-name "${stack}" --change-set-name "${cs}" || return 1
  if ! aws cloudformation wait stack-update-complete --region "${AWS_REGION}" --stack-name "${stack}"; then
    sl_report_failed_stack "${stack}"
    return 1
  fi
  reason="$(sl_stack_status "${stack}")"
  [[ "${reason}" == "UPDATE_COMPLETE" ]] || { echo "   ${stack} is ${reason}, expected UPDATE_COMPLETE" >&2; return 1; }
  state_set '.checkpoints.albRepointed = true' || return 1
}

# p3_wait_outage_end <alb-arn> <alb-dns>: targets healthy and an API request through the ALB returns non-5xx.
p3_wait_outage_end() {
  local arn="$1" host="$2" deadline tg th code bad
  [[ -z "$(state_get .outage.end)" ]] || { echo "   outageEnd already recorded"; return 0; }
  STEP="phase3_redeploy: wait for healthy targets and a non-5xx API response"
  deadline=$(( $(date +%s) + 600 ))
  while :; do
    bad=0
    local -a tgs=()
    mapfile -t tgs < <(aws elbv2 describe-target-groups --region "${AWS_REGION}" --load-balancer-arn "${arn}" --query 'TargetGroups[].TargetGroupArn' --output text | tr '\t' '\n' | sed '/^$/d')
    [[ ${#tgs[@]} -gt 0 ]] || bad=1
    for tg in "${tgs[@]}"; do
      th="$(aws elbv2 describe-target-health --region "${AWS_REGION}" --target-group-arn "${tg}" --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)" || th=0
      [[ "${th}" =~ ^[0-9]+$ && "${th}" -gt 0 ]] || bad=1
    done
    code="$(curl -s -o /dev/null -m 10 -w '%{http_code}' "http://${host}/api/users?limit=1" || true)"
    if [[ ${bad} -eq 0 && "${code}" =~ ^[1-4][0-9][0-9]$ ]]; then break; fi
    if (( $(date +%s) >= deadline )); then echo "   targets not healthy or API still answers '${code}' after 10 minutes" >&2; return 1; fi
    sleep 10
  done
  state_set '.outage.end = $t' --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
  echo "   outageEnd recorded (API answered ${code})"
}

p3_deploy_observability() {
  local arn="$1" name started full tmp
  name="$(stack_of 09-observability)"; started="$(state_get .startedAt)"
  STEP="phase3_redeploy: deploy 09-observability"
  if sl_redeploy_step_done "${name}" "${started}"; then echo "   09-observability: already redeployed, skipping"; return 0; fi
  full="${arn#*:loadbalancer/}"
  [[ "${full}" == app/*/* ]] || { echo "   cannot derive AlbFullName from ${arn}" >&2; return 1; }
  tmp="${IAC_DIR}/../.tmp/switch-params-09-${ENV}.json"; mkdir -p "$(dirname "${tmp}")"
  jq --arg a "${full}" '.["09-observability"].AlbFullName = $a' "${P3_PARAMS}" > "${tmp}" || return 1
  "${SCRIPT_DIR}/deploy.sh" "${ENV}" --params "${tmp}" --only 09-observability --apply || { sl_report_failed_stack "${name}"; return 1; }
  sl_redeploy_step_done "${name}" "${started}" || { sl_report_failed_stack "${name}"; echo "   09-observability is not complete" >&2; return 1; }
  state_set '.checkpoints.redeployed += ["09-observability"]' || return 1
}

phase3_redeploy() {
  local host arn
  [[ -n "${IMAGE_TAG}" ]] || { echo "   --image-tag is required" >&2; return 1; }
  P3_PARAMS="$(cd "$(dirname "${PARAMS}")" && pwd)/$(basename "${PARAMS}")"
  p3_deploy_stacks || return 1
  p3_prepare || return 1
  p3_restore_and_compare || return 1
  p3_start_services || return 1
  STEP="phase3_redeploy: resolve the new ALB"
  host="$(kubectl get ingress ridenow -n "${K8S_NS}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)"
  [[ -n "${host}" ]] || { echo "   the Ingress has no ALB address" >&2; return 1; }
  arn="$(p3_alb_arn)"; [[ -n "${arn}" ]] || { echo "   cannot find load balancer ridenow-${ENV}-alb" >&2; return 1; }
  p3_repoint_frontend "${host}" || return 1
  p3_wait_outage_end "${arn}" "${host}" || return 1
  p3_deploy_observability "${arn}" || return 1
  echo "   redeploy complete; ALB ${host}"
}
# ---- Phase 4: verify and report (Requirements 12.6, 12.10, 12.11, 13.8, 13.9) -----
P4_FAILS=0
p4_check() { # <PASS|FAIL> <message>
  if [[ "$1" == "PASS" ]]; then echo "   PASS  $2"; else echo "   FAIL  $2"; P4_FAILS=$((P4_FAILS + 1)); fi
}
p4_ecr_tags() {
  local tags="{}" repo
  for repo in $(aws ecr describe-repositories --region "${AWS_REGION}" --query "repositories[?starts_with(repositoryName,'ridenow/')].repositoryName" --output text); do
    tags="$(jq -c --arg r "${repo}" --argjson t "$(aws ecr list-images --region "${AWS_REGION}" --repository-name "${repo}" \
      --query 'imageIds[?imageTag!=`null`].imageTag' --output json)" '. + {($r): ($t | sort)}' <<<"${tags}")" || return 1
  done
  echo "${tags}"
}
p4_check_unchanged() {
  local want got layer bucket count tags
  STEP="phase4_verify: CloudFront identity"
  want="$(state_get .frontend.distributionId)"; got="$(stack_output 08-frontend DistributionId)"
  if [[ -n "${want}" && "${got}" == "${want}" ]]; then p4_check PASS "DistributionId ${got}"; else p4_check FAIL "DistributionId recorded '${want}', now '${got}'"; fi
  want="$(state_get .frontend.distributionDomain)"; got="$(stack_output 08-frontend DistributionDomain)"
  if [[ -n "${want}" && "${got}" == "${want}" ]]; then p4_check PASS "DistributionDomain ${got}"; else p4_check FAIL "DistributionDomain recorded '${want}', now '${got}'"; fi
  STEP="phase4_verify: unchanged stacks"
  for layer in "${UNTOUCHED[@]}"; do
    local rid rcreated rstatus nid ncreated nstatus ok=1
    rid="$(state_get ".untouched[\"${layer}\"].stackId")"; rcreated="$(state_get ".untouched[\"${layer}\"].created")"
    rstatus="$(state_get ".untouched[\"${layer}\"].status")"
    nid="$(sl_stack_id "$(stack_of "${layer}")")"; ncreated="$(sl_stack_creation_time "$(stack_of "${layer}")")"
    nstatus="$(sl_stack_status "$(stack_of "${layer}")")"
    [[ -n "${rid}" && "${nid}" == "${rid}" ]] || ok=0
    [[ -n "${rcreated}" && "${ncreated}" == "${rcreated}" ]] || ok=0
    if [[ "${layer}" == "08-frontend" ]]; then
      [[ "${nstatus}" == "${rstatus}" || "${nstatus}" == "UPDATE_COMPLETE" ]] || ok=0
    else
      [[ "${nstatus}" == "${rstatus}" ]] || ok=0
    fi
    if [[ ${ok} -eq 1 ]]; then p4_check PASS "${layer}: StackId, CreationTime unchanged, status ${nstatus}"
    else p4_check FAIL "${layer}: recorded ${rid} ${rcreated} ${rstatus}; now ${nid} ${ncreated} ${nstatus}"; fi
  done
  STEP="phase4_verify: ECR tags and frontend bucket"
  tags="$(p4_ecr_tags)" || tags=""
  if [[ -n "${tags}" && "$(jq -cS . <<<"${tags}")" == "$(jq -cS '.ecrTags // {}' "$(sl_state_file "${ENV}")")" ]]; then
    p4_check PASS "ECR image tags unchanged"
  else p4_check FAIL "ECR image tags differ from the record"; fi
  bucket="$(state_get .frontendBucket.name)"
  count="$(aws s3 ls "s3://${bucket}" --recursive --region "${AWS_REGION}" 2>/dev/null | wc -l | tr -d ' ')"
  want="$(state_get .frontendBucket.objectCount)"
  if [[ -n "${want}" && "${count}" == "${want}" ]]; then p4_check PASS "frontend bucket object count ${count}"
  else p4_check FAIL "frontend bucket object count recorded '${want}', now '${count}'"; fi
}
p4_api_test() {
  local host pf rc ps
  STEP="phase4_verify: API test"
  host="$(kubectl get ingress ridenow -n "${K8S_NS}" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)"
  if [[ -z "${host}" ]]; then P4_API_RESULT="FAIL"; p4_check FAIL "API test not run: the Ingress has no ALB address"; return 0; fi
  kubectl port-forward -n "${K8S_NS}" svc/matching-service 18085:8085 --address 0.0.0.0 >/dev/null 2>&1 &
  pf=$!
  for _ in $(seq 1 20); do
    curl -s -o /dev/null -m 3 "http://localhost:18085/api/matching/trips/00000000-0000-0000-0000-000000000000/offers" && break
    sleep 1
  done
  local script="${IAC_DIR}/../scripts/api-test.ps1"
  if command -v pwsh >/dev/null; then ps=(pwsh -NoProfile -File "${script}")
  elif command -v powershell.exe >/dev/null; then
    ps=(powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "${script}" 2>/dev/null || wslpath -w "${script}")")
  else kill "${pf}" 2>/dev/null || true; P4_API_RESULT="FAIL"; p4_check FAIL "API test not run: PowerShell is not installed"; return 0; fi
  rc=0
  "${ps[@]}" -BaseUrl "http://${host}" -MatchUrl http://localhost:18085 -SkipHealth || rc=$?
  kill "${pf}" 2>/dev/null || true
  if [[ ${rc} -eq 0 ]]; then P4_API_RESULT="PASS"; p4_check PASS "API test passed"; else P4_API_RESULT="FAIL"; p4_check FAIL "API test failed (exit ${rc})"; fi
}
p4_row_counts() {
  local dir svc
  dir="$(state_get .backup.localDir)"
  printf '   %-13s %-40s %10s %10s  %s\n' SERVICE TABLE OLD NEW MATCH
  for svc in "${OLD_DB_SERVICES[@]}"; do
    if [[ ! -f "${dir}/${svc}.counts.tsv" || ! -f "${dir}/${svc}.counts.new.tsv" ]]; then
      echo "   ${svc}: count files not found in ${dir:-<no local dir>}"; continue
    fi
    awk -F'\t' -v svc="${svc}" '
      FILENAME == ARGV[1] { if (NF >= 2) o[$1] = $2; next }
      { if (NF >= 2) n[$1] = $2 }
      END {
        for (t in o) k[t] = 1
        for (t in n) k[t] = 1
        for (t in k) {
          ov = (t in o) ? o[t] : "MISSING"; nv = (t in n) ? n[t] : "MISSING"
          printf "   %-13s %-40s %10s %10s  %s\n", svc, t, ov, nv, (ov == nv) ? "MATCH" : "DIFF"
        }
      }' <(tr -d '\r' < "${dir}/${svc}.counts.tsv") <(tr -d '\r' < "${dir}/${svc}.counts.new.tsv") | sort
  done
}
p4_report() {
  local s e dur="n/a" sf
  sf="$(sl_state_file "${ENV}")"
  s="$(state_get .outage.start)"; e="$(state_get .outage.end)"
  if [[ -n "${s}" && -n "${e}" ]]; then
    dur="$(( $(sl_ts_epoch "${e}") - $(sl_ts_epoch "${s}") )) seconds"
  fi
  echo ""
  echo "================ SWITCH REPORT (${ENV}) ================"
  echo "Stacks deleted    : $(jq -r '(.checkpoints.deleted // []) | join(", ")' "${sf}")"
  echo "Stacks redeployed : $(jq -r '(.checkpoints.redeployed // []) | join(", ")' "${sf}")"
  echo "Snapshot ids      : $(jq -r '(.snapshots // []) | join(", ")' "${sf}")"
  echo "Backup location   : s3://$(state_get .backup.bucket)/$(state_get .backup.prefix)/ (local: $(state_get .backup.localDir)); left in place"
  echo "Row counts        :"
  p4_row_counts
  echo "Outage start      : ${s:-n/a}"
  echo "Outage end        : ${e:-n/a}"
  echo "Outage duration   : ${dur}"
  echo "CloudFront URL    : https://$(state_get .frontend.distributionDomain)"
  echo "API test          : ${P4_API_RESULT}"
  echo "Result            : $([[ ${P4_FAILS} -eq 0 ]] && echo PASS || echo "FAIL (${P4_FAILS} check(s))")"
}
phase4_verify() {
  P4_FAILS=0; P4_API_RESULT="NOT RUN"
  p4_check_unchanged
  p4_api_test
  p4_report
  [[ ${P4_FAILS} -eq 0 ]]
}

# run_phase <name> <function>: skip when already complete, else run, mark, copy state.
run_phase() {
  local name="$1" fn="$2"
  if state_has ".phases // [] | index(\"${name}\") != null"; then
    echo "== ${name}: already complete, skipping =="
    return 0
  fi
  STEP="${name}"
  echo "== ${name} =="
  "${fn}" || fail "${name} did not complete"
  state_set '.phases = ((.phases // []) + [$p])' --arg p "${name}"
  push_state
}

# ---- main --------------------------------------------------------------------
print_plan
print_current_state
if [[ ${APPLY} -eq 0 ]]; then
  echo "Nothing was changed. Re-run with --apply."
  exit 0
fi

STEP="confirmation"
read -r -p "Type the environment name (${ENV}) to start the switch: " typed
[[ "${typed}" == "${ENV}" ]] || { echo "Confirmation did not match. Nothing was changed." >&2; exit 1; }

STEP="state file"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" || fail "aws sts get-caller-identity failed"
BACKUP_BUCKET="${BACKUP_BUCKET:-ridenow-${ENV}-migration-backup-${ACCOUNT_ID}-${AWS_REGION}}"
sl_state_init "${ENV}" "${PARAMS}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" || fail "state file belongs to another profile file"

preflight
state_set '.waitAlbMinutes = ($m | tonumber)' --arg m "${WAIT_ALB_MINUTES}"
push_state

run_phase phase1_backup   phase1_backup
run_phase phase2_delete   phase2_delete
run_phase phase3_redeploy phase3_redeploy
run_phase phase4_verify   phase4_verify
echo "Switch complete."
