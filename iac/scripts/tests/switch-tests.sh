#!/usr/bin/env bash
#
# switch-tests.sh - stubbed tests for switch-to-low-cost.sh, teardown.sh and lib/switch-lib.sh.
#
# No AWS account and no cluster are used. Every scenario copies the scripts into a fresh
# sandbox directory and puts stub `aws`, `kubectl`, `curl`, `pwsh`, `sleep` and `date`
# first on PATH. The stubs keep a small fake CloudFormation state on disk, log every call
# to $LOG and read recorded JSON from tests/fixtures/. deploy.sh, deploy-and-test.sh and
# cleanup-cluster.sh are replaced by logging stubs inside the sandbox.
#
# Failure injection (environment variables read by the stubs):
#   FAIL_ON=<text>        any stubbed call whose logged line contains <text> exits non-zero
#   ALB_NEVER_GONE=1      the load balancer never disappears
#   COUNT_MISMATCH=1      row counts after pg_restore differ from the dump
#   CORRUPT_UPLOAD=1      uploaded dumps are altered, so the read-back sha256 differs
#   CS_FIXTURE=<name>     describe-change-set returns fixtures/<name>.json (default cs-safe)
#   MISMATCH=id|domain    the CloudFront id or domain changes when 08 is updated
#   FAST_CLOCK=1          `date +%s` jumps 10 minutes per call (instant timeouts)
#
# Usage: bash iac/scripts/tests/switch-tests.sh        (needs bash 4+, jq, GNU date)
#
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_SRC="$(cd "${HERE}/.." && pwd)"
IAC_SRC="$(cd "${SCRIPTS_SRC}/.." && pwd)"
FIXTURES="${HERE}/fixtures"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/switch-tests.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }

export AWS_REGION=ap-southeast-1
REGION="${AWS_REGION}"
PASS=0; FAILS=0
DELETE_SEQ="09-observability 07-eks-addons 06-eks-cluster 05-messaging 04-data 02-network"
DEPLOY_SEQ="02-network 04-data 05-messaging 06-eks-cluster 07-eks-addons 09-observability"
WRITES='^(aws (cloudformation (delete-stack|create-stack|update-stack|create-change-set|execute-change-set|delete-change-set)|rds (create-|delete-|modify-)|s3 (cp|rm|mv|sync)|s3api (create-|put-|delete-)|sqs purge)|kubectl (apply|delete|scale|exec|patch|port-forward)|deploy\.sh|deploy-and-test\.sh|cleanup-cluster\.sh)'

# ---- assertions ---------------------------------------------------------------
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAILS=$((FAILS + 1)); echo "  FAIL $1"; [[ -z "${2:-}" ]] || printf '%s\n' "$2" | sed 's/^/       /'; }
check() { # <description> <command...>: ok when the command succeeds
  local d="$1"; shift
  if "$@"; then ok "${d}"; else bad "${d}"; fi
}
eq() { # <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected: $2
actual:   $3"; fi
}
log_has() { grep -Eq -- "$1" "${LOG}"; }
log_lacks() { ! grep -Eq -- "$1" "${LOG}"; }
first_line() { grep -En -m1 -- "$1" "${LOG}" | cut -d: -f1; }
# before <regex-a> <regex-b>: first match of a is on an earlier line than the first match of b
before() {
  local a b; a="$(first_line "$1")"; b="$(first_line "$2")"
  [[ -n "${a}" && -n "${b}" && "${a}" -lt "${b}" ]]
}
delete_seq() { grep -oE 'delete-stack --region [^ ]+ --stack-name ridenow-prod-[0-9]+-[a-z-]+' "${LOG}" | sed 's/.*ridenow-prod-//' | tr '\n' ' ' | sed 's/ $//'; }
deploy_seq() { grep -oE '^deploy\.sh .*--only [^ ]+' "${LOG}" | sed 's/.*--only //' | tr '\n' ' ' | sed 's/ $//'; }
write_calls() { grep -E "${WRITES}" "${LOG}" || true; }
no_delete_stack() { log_lacks 'delete-stack'; }
no_calls_after() { # <regex of the failing call>: no write call follows the first match
  local n; n="$(first_line "$1")"
  [[ -n "${n}" ]] || return 1
  ! tail -n +"$((n + 1))" "${LOG}" | grep -Eq "${WRITES}"
}
# no write call names 01-iam, 03-ecr or 08-frontend, except change-set calls on 08
guarded_untouched() {
  ! grep -E "${WRITES}" "${LOG}" | grep -E 'ridenow-prod-(01-iam|03-ecr|08-frontend)|--only (01-iam|03-ecr|08-frontend)' \
      | grep -Ev '^aws cloudformation (create|execute|delete)-change-set .*ridenow-prod-08-frontend' | grep -q .
}
only_08_change_set_calls() { # the 08 write calls are exactly one create and one execute change set
  local c e
  c="$(grep -cE '^aws cloudformation create-change-set .*ridenow-prod-08-frontend' "${LOG}")"
  e="$(grep -cE '^aws cloudformation execute-change-set .*ridenow-prod-08-frontend' "${LOG}")"
  [[ "${c}" == 1 && "${e}" == 1 ]]
}

# ---- stubs --------------------------------------------------------------------
STUBS="${WORK}/stubs"
mkdir -p "${STUBS}"

cat > "${STUBS}/aws" <<'EOF'
#!/usr/bin/env bash
ST="${FX}/stacks"
line="aws $*"
printf '%s\n' "${line//$'\n'/ }" >> "${LOG}"
if [[ -n "${FAIL_ON:-}" && "${line}" == *"${FAIL_ON}"* ]]; then
  echo "stub aws: injected failure: ${line}" >&2; exit 255
fi
getarg() { local k="$1"; shift; while [[ $# -gt 0 ]]; do if [[ "$1" == "${k}" ]]; then echo "$2"; return; fi; shift; done; }
svc="${1:-}"; op="${2:-}"; sub="${3:-}"
name="$(getarg --stack-name "$@")"
query="$(getarg --query "$@")"
exists() { [[ -f "${ST}/${name}.status" ]]; }
case "${svc} ${op}" in
  "sts get-caller-identity") echo 111111111111 ;;
  "cloudformation describe-stacks")
    exists || { echo "An error occurred (ValidationError): Stack ${name} does not exist" >&2; exit 254; }
    [[ -n "${query}" ]] || { echo '{}'; exit 0; }
    case "${query}" in
      *Outputs*) k="${query#*OutputKey==\'}"; k="${k%%\'*}"; cat "${ST}/${name}.out.${k}" 2>/dev/null || echo None ;;
      *Parameters\[\].ParameterKey*) for f in "${ST}/${name}".param.*; do [[ -e "${f}" ]] && printf '%s\t' "${f##*.param.}"; done; echo ;;
      *Parameters*) k="${query#*ParameterKey==\'}"; k="${k%%\'*}"; cat "${ST}/${name}.param.${k}" 2>/dev/null || echo None ;;
      *StackStatusReason*) echo None ;;
      *StackStatus*) cat "${ST}/${name}.status" ;;
      *CreationTime*) cat "${ST}/${name}.created" ;;
      *StackId*) cat "${ST}/${name}.id" ;;
      *) echo None ;;
    esac ;;
  "cloudformation delete-stack") rm -f "${ST}/${name}".* ;;
  "cloudformation wait") : ;;
  "cloudformation describe-stack-events") : ;;
  "cloudformation list-exports") echo db.example.com ;;
  "cloudformation list-stack-resources") printf 'ridenow-prod-user-db\tridenow-prod-driver-db\tridenow-prod-trip-db\tridenow-prod-payment-db\tridenow-prod-matching-db\tridenow-prod-notification-db\n' ;;
  "cloudformation create-change-set")
    for a in "$@"; do [[ "${a}" == ParameterKey=AlbDnsName,ParameterValue=* ]] && echo "${a#*ParameterValue=}" > "${FX}/cs_alb"; done ;;
  "cloudformation execute-change-set")
    echo UPDATE_COMPLETE > "${ST}/${name}.status"
    [[ -f "${FX}/cs_alb" ]] && cp "${FX}/cs_alb" "${ST}/${name}.param.AlbDnsName"
    [[ "${MISMATCH:-}" == id ]] && echo E999ZZZ > "${ST}/${name}.out.DistributionId"
    [[ "${MISMATCH:-}" == domain ]] && echo d999.cloudfront.net > "${ST}/${name}.out.DistributionDomain" ;;
  "cloudformation delete-change-set") : ;;
  "cloudformation describe-change-set")
    if [[ -n "${query}" ]]; then printf 'FAILED\tstub\n'; else cat "${FIXTURES}/${CS_FIXTURE:-cs-safe}.json"; fi ;;
  "elbv2 describe-load-balancers")
    [[ -f "${FX}/alb" ]] || { echo "LoadBalancerNotFound" >&2; exit 254; }
    echo "arn:aws:elasticloadbalancing:ap-southeast-1:111111111111:loadbalancer/app/ridenow-prod-alb/abc123" ;;
  "elbv2 describe-target-groups") echo "arn:aws:elasticloadbalancing:ap-southeast-1:111111111111:targetgroup/tg1/1" ;;
  "elbv2 describe-target-health") echo 1 ;;
  "rds create-db-snapshot"|"rds wait") : ;;
  "rds describe-db-instances")
    case "${query}" in *EngineVersion*) echo 17.2 ;; *) echo db.example.com ;; esac ;;
  "rds describe-db-snapshots") echo available ;;
  "s3 ls") for i in 1 2 3; do echo "2026-01-01 00:00:00 10 file${i}.html"; done ;;
  "s3 cp")
    src="$3"; dst="$4"; rec=""; [[ "$*" == *--recursive* ]] && rec=1
    if [[ "${src}" == s3://* ]]; then
      p="${FX}/s3/${src#s3://}"; [[ -n "${rec}" ]] && { mkdir -p "${dst}"; cp -r "${p%/}/." "${dst}/"; } || cp "${p}" "${dst}"
    else
      p="${FX}/s3/${dst#s3://}"
      if [[ -n "${rec}" ]]; then
        mkdir -p "${p}"; cp -r "${src%/}/." "${p}/"
        [[ -n "${CORRUPT_UPLOAD:-}" ]] && for f in "${p}"/*.dump; do printf 'x' >> "${f}"; done
      else mkdir -p "$(dirname "${p}")"; cp "${src}" "${p}"; fi
    fi ;;
  "s3api head-bucket") [[ -f "${FX}/bucket" ]] || exit 255 ;;
  "s3api create-bucket") touch "${FX}/bucket" ;;
  "s3api list-object-versions") echo '{}' ;;
  "s3api "*) : ;;
  "ecr describe-repositories") printf 'ridenow/user-service\tridenow/trip-service\n' ;;
  "ecr list-images") echo '["v2","v1"]' ;;
  "sqs get-queue-url") echo "http://sqs.example/$(getarg --queue-name "$@")" ;;
  "sqs get-queue-attributes") cat "${FIXTURES}/sqs-attributes.json" ;;
  "eks update-kubeconfig") : ;;
  *) : ;;
esac
exit 0
EOF

cat > "${STUBS}/kubectl" <<'EOF'
#!/usr/bin/env bash
line="kubectl $*"
printf '%s\n' "${line//$'\n'/ }" >> "${LOG}"
if [[ -n "${FAIL_ON:-}" && "${line}" == *"${FAIL_ON}"* ]]; then
  echo "stub kubectl: injected failure: ${line}" >&2; exit 1
fi
drop_alb() { [[ -n "${ALB_NEVER_GONE:-}" ]] || rm -f "${FX}/alb"; }
case "$*" in
  "config current-context") echo "arn:aws:eks:ap-southeast-1:111111111111:cluster/ridenow-prod" ;;
  *"get deployment"*"{.spec.replicas}"*) echo 2 ;;
  *"get deployment"*"{.status.replicas}"*) echo 0 ;;
  *"get deployment"*) : ;;
  *"get hpa"*) cat "${FIXTURES}/hpa-list.json" ;;
  *"get ingress"*) echo new-alb.elb.amazonaws.com ;;
  *"delete -f"*ingress*|*"delete ingress"*) drop_alb ;;
  *"apply -f -"*) cat > /dev/null ;;
  *" cp "*)
    # kubectl -n ns cp <local> db-tools:<remote>: remember the size the pod would hold
    src="${@: -2:1}"; dst="${@: -1}"; mkdir -p "${FX}/pod"
    wc -c < "${src}" | tr -d ' ' > "${FX}/pod/$(basename "${dst#*:}")" ;;
  *" exec "*"wc -c"*)
    cmd="${*: -1}"; f="$(sed -E "s/.*< '([^']+)'.*/\1/" <<<"${cmd}")"
    cat "${FX}/pod/$(basename "${f}")" ;;
  *" exec "*)
    cmd="${*: -1}"; in="$(cat)"; db=""
    [[ "${cmd}" =~ PGDATABASE=([a-z]+)_service ]] && db="${BASH_REMATCH[1]}"
    case "${cmd}" in
      *"pg_restore --list"*) : ;;
      *pg_restore*) touch "${FX}/restored" ;;
      *pg_dump*) echo "DUMP-${db}" ;;
      *psql*)
        case "${in}" in
          *server_version*) echo 17.2 ;;
          *pg_extension*) echo uuid-ossp ;;
          *query_to_xml*)
            if [[ -n "${COUNT_MISMATCH:-}" && -f "${FX}/restored" ]]; then printf 'public.%s\t6\n' "${db}"; else printf 'public.%s\t5\n' "${db}"; fi ;;
          *"from pg_class"*) echo 0 ;;
        esac ;;
    esac ;;
esac
exit 0
EOF

cat > "${STUBS}/curl" <<'EOF'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "${LOG}"
printf '200'
EOF
cat > "${STUBS}/pwsh" <<'EOF'
#!/usr/bin/env bash
printf 'pwsh %s\n' "$*" >> "${LOG}"
[[ -z "${FAIL_ON:-}" || "pwsh $*" != *"${FAIL_ON}"* ]]
EOF
printf '#!/usr/bin/env bash\nexit 0\n' > "${STUBS}/sleep"
cat > "${STUBS}/date" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == "+%s" && -n "${FAST_CLOCK:-}" ]]; then
  off="$(cat "${FX}/clockoff" 2>/dev/null || echo 0)"; off=$((off + 600)); echo "${off}" > "${FX}/clockoff"
  echo $(( $(/usr/bin/date +%s) + off ))
else
  exec /usr/bin/date "$@"
fi
EOF
chmod +x "${STUBS}"/*

# script stubs placed in the sandbox in place of the real deploy.sh, deploy-and-test.sh, cleanup-cluster.sh
cat > "${WORK}/deploy.sh.stub" <<'EOF'
#!/usr/bin/env bash
line="deploy.sh $*"
printf '%s\n' "${line}" >> "${LOG}"
params=""; only=""
while [[ $# -gt 0 ]]; do case "$1" in --params) params="$2"; shift 2 ;; --only) only="$2"; shift 2 ;; *) shift ;; esac; done
[[ "${only}" == 09-observability ]] && printf 'AlbFullName=%s\n' "$(jq -r '.["09-observability"].AlbFullName // empty' "${params}")" >> "${LOG}"
if [[ -n "${FAIL_ON:-}" && "${line}" == *"${FAIL_ON}"* ]]; then echo "stub deploy.sh: injected failure" >&2; exit 1; fi
n="ridenow-prod-${only}"; ST="${FX}/stacks"
echo CREATE_COMPLETE > "${ST}/${n}.status"
echo "$(/usr/bin/date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%S).123456+00:00" > "${ST}/${n}.created"
echo "arn:aws:cloudformation:ap-southeast-1:111111111111:stack/${n}/new-${only}" > "${ST}/${n}.id"
[[ "${only}" == 04-data ]] && echo shared > "${ST}/${n}.param.DbTopology"
exit 0
EOF
cat > "${WORK}/deploy-and-test.sh.stub" <<'EOF'
#!/usr/bin/env bash
line="deploy-and-test.sh $*"
printf '%s\n' "${line}" >> "${LOG}"
if [[ -n "${FAIL_ON:-}" && "${line}" == *"${FAIL_ON}"* ]]; then echo "stub deploy-and-test.sh: injected failure" >&2; exit 1; fi
[[ "${line}" == *"--phase services"* ]] && touch "${FX}/alb"
exit 0
EOF
cat > "${WORK}/cleanup-cluster.sh.stub" <<'EOF'
#!/usr/bin/env bash
line="cleanup-cluster.sh $*"
printf '%s\n' "${line}" >> "${LOG}"
if [[ -n "${FAIL_ON:-}" && "${line}" == *"${FAIL_ON}"* ]]; then exit 1; fi
exit 0
EOF

# ---- sandbox ------------------------------------------------------------------
N=0
new_env() { # fresh sandbox, fake stacks 01-09, ALB present
  N=$((N + 1))
  SB="${WORK}/sb${N}"; FX="${SB}/fx"; LOG="${SB}/calls.log"; OUT="${SB}/out.txt"
  mkdir -p "${SB}/iac" "${FX}/stacks" "${SB}/.tmp"
  cp -r "${SCRIPTS_SRC}" "${SB}/iac/scripts"; rm -rf "${SB}/iac/scripts/tests"
  cp -r "${IAC_SRC}/k8s" "${SB}/iac/k8s"; cp -r "${IAC_SRC}/params" "${SB}/iac/params"
  cp "${WORK}/deploy.sh.stub" "${SB}/iac/scripts/deploy.sh"
  cp "${WORK}/deploy-and-test.sh.stub" "${SB}/iac/scripts/deploy-and-test.sh"
  cp "${WORK}/cleanup-cluster.sh.stub" "${SB}/iac/scripts/cleanup-cluster.sh"
  chmod +x "${SB}/iac/scripts/"*.sh
  : > "${LOG}"
  local l n
  for l in 01-iam 02-network 03-ecr 04-data 05-messaging 06-eks-cluster 07-eks-addons 08-frontend 09-observability; do
    n="ridenow-prod-${l}"
    echo CREATE_COMPLETE > "${FX}/stacks/${n}.status"
    echo "2020-01-01T00:00:00.123456+00:00" > "${FX}/stacks/${n}.created"
    echo "arn:aws:cloudformation:ap-southeast-1:111111111111:stack/${n}/old-${l}" > "${FX}/stacks/${n}.id"
  done
  echo E123ABC > "${FX}/stacks/ridenow-prod-08-frontend.out.DistributionId"
  echo d111.cloudfront.net > "${FX}/stacks/ridenow-prod-08-frontend.out.DistributionDomain"
  echo ridenow-prod-frontend > "${FX}/stacks/ridenow-prod-08-frontend.out.BucketName"
  echo old-alb.example.com > "${FX}/stacks/ridenow-prod-08-frontend.param.AlbDnsName"
  echo PriceClass_100 > "${FX}/stacks/ridenow-prod-08-frontend.param.PriceClass"
  touch "${FX}/alb"
}
stub_env() { # run "$@" inside the sandbox with the stubs first on PATH; stdin is $INPUT
  ( cd "${SB}/iac/scripts" && PATH="${STUBS}:${PATH}" FX="${FX}" LOG="${LOG}" FIXTURES="${FIXTURES}" "$@" )
}
INPUT=$'prod\ndiscard\n'
run_switch() { # [extra args]; sets RC, writes ${OUT}
  stub_env bash ./switch-to-low-cost.sh prod --params ../params/low-cost.json --image-tag t1 "$@" <<<"${INPUT}" > "${OUT}" 2>&1
  RC=$?
}
run_teardown() {
  stub_env bash ./teardown.sh prod --params ../params/low-cost.json "$@" <<<"${INPUT}" > "${OUT}" 2>&1
  RC=$?
}
out_show() { sed 's/^/       | /' "${OUT}" | tail -n 25; }
FAIL_DEL() { echo "delete-stack --region ${REGION} --stack-name ridenow-prod-$1"; }
rerun_clean() { : > "${LOG}"; }

echo "== dry run =="
new_env
run_switch
eq "dry run exits 0" 0 "${RC}"
eq "dry run logs zero write calls" "" "$(write_calls)"
check "dry run prints 'Nothing was changed'" grep -q 'Nothing was changed' "${OUT}"
eq "dry run lists delete order" "Stacks to delete (in order):   ${DELETE_SEQ}" "$(grep '^Stacks to delete' "${OUT}")"
eq "dry run lists untouched stacks" "Stacks left untouched:         01-iam 03-ecr 08-frontend" "$(grep '^Stacks left untouched' "${OUT}")"
eq "dry run lists redeploy order" "Stacks to redeploy (in order): ${DEPLOY_SEQ}" "$(grep '^Stacks to redeploy' "${OUT}")"
check "dry run order: delete, untouched, redeploy" bash -c "a=\$(grep -n '^Stacks to delete' '${OUT}' | cut -d: -f1); b=\$(grep -n '^Stacks left' '${OUT}' | cut -d: -f1); c=\$(grep -n '^Stacks to redeploy' '${OUT}' | cut -d: -f1); [[ \$a -lt \$b && \$b -lt \$c ]]"
eq "dry run writes no state file" "" "$(ls "${SB}/.tmp" 2>/dev/null)"
new_env
run_teardown
eq "teardown dry run exits 0" 0 "${RC}"
eq "teardown dry run logs zero write calls" "" "$(write_calls)"

echo "== --apply, full run =="
new_env
run_switch --apply
if [[ ${RC} -ne 0 ]]; then out_show; fi
eq "apply exits 0" 0 "${RC}"
eq "delete-stack order" "${DELETE_SEQ}" "$(delete_seq)"
eq "deploy order" "${DEPLOY_SEQ}" "$(deploy_seq)"
check "no write call names 01, 03 or 08 except the 08 change set" guarded_untouched
check "08 gets exactly one create and one execute change set" only_08_change_set_calls
check "no object delete in any bucket" log_lacks 's3 rm|delete-objects|s3api delete'
check "no delete-db-instance" log_lacks 'delete-db-instance'
check "snapshot created and awaited before the 04 delete" before 'rds create-db-snapshot' 'delete-stack .*04-data'
check "snapshot wait precedes the 04 delete" before 'rds wait db-snapshot-available' 'delete-stack .*04-data'
check "ALB checked before the first delete-stack" before 'elbv2 describe-load-balancers' 'delete-stack'
check "09 deployed with AlbFullName from the ALB ARN" log_has '^AlbFullName=app/ridenow-prod-alb/abc123$'
check "08 AlbDnsName updated to the new ALB" grep -q new-alb.elb.amazonaws.com "${FX}/stacks/ridenow-prod-08-frontend.param.AlbDnsName"
check "report shows PASS" grep -q 'Result *: PASS' "${OUT}"
check "services started only after the restore" before 'pg_restore --no-owner' '--phase services'
check "prepare before services" before '--phase prepare' '--phase services'

echo "== change_set_is_safe =="
new_env
cs_eval() { # <fixture> -> exit status of change_set_json_is_safe
  ( source "${SB}/iac/scripts/lib/switch-lib.sh"; change_set_json_is_safe "$(cat "${FIXTURES}/$1.json")" ) >/dev/null 2>&1
}
cs_via_aws() { # same through change_set_is_safe and the stubbed describe-change-set
  ( export PATH="${STUBS}:${PATH}" FX LOG FIXTURES CS_FIXTURE="$1"; source "${SB}/iac/scripts/lib/switch-lib.sh"; change_set_is_safe ridenow-prod-08-frontend cs1 ) >/dev/null 2>&1
}
check "accepts distribution Modify, Replacement False" cs_eval cs-safe
check "accepts it through change_set_is_safe" cs_via_aws cs-safe
for f in cs-remove cs-replace-true cs-replace-conditional cs-bucket-modify cs-function-modify cs-distribution-add; do
  if cs_eval "${f}"; then bad "rejects ${f}"; else ok "rejects ${f}"; fi
  if cs_via_aws "${f}"; then bad "rejects ${f} through change_set_is_safe"; else ok "rejects ${f} through change_set_is_safe"; fi
done
# a rejected change set in the switch: deleted, not executed, non-zero exit, 09 not deployed
for f in cs-remove cs-replace-true cs-replace-conditional cs-bucket-modify cs-function-modify; do
  new_env
  CS_FIXTURE="${f}" run_switch --apply
  if [[ ${RC} -ne 0 ]]; then ok "switch stops on ${f}"; else bad "switch stops on ${f}"; fi
  check "  ${f}: change set deleted, never executed" bash -c "grep -q 'delete-change-set' '${LOG}' && ! grep -q 'execute-change-set' '${LOG}'"
  check "  ${f}: 09 not deployed" log_lacks '--only 09-observability'
done

echo "== stack delete failure stops later calls =="
for s in ${DELETE_SEQ}; do
  new_env
  FAIL_ON="$(FAIL_DEL "${s}")" run_switch --apply
  if [[ ${RC} -ne 0 ]]; then ok "${s}: delete failure exits non-zero"; else bad "${s}: delete failure exits non-zero"; fi
  check "${s}: no later write call" no_calls_after "$(FAIL_DEL "${s}")"
  check "${s}: no deploy" log_lacks '^deploy\.sh'
  check "${s}: names the stack in the error" grep -q "SWITCH FAILED" "${OUT}"
done
new_env
FAIL_ON="wait stack-delete-complete --region ${REGION} --stack-name ridenow-prod-05-messaging" run_switch --apply
if [[ ${RC} -ne 0 ]]; then ok "05: failed delete wait exits non-zero"; else bad "05: failed delete wait exits non-zero"; fi
check "05: 04 and 02 never deleted" log_lacks 'delete-stack .*(04-data|02-network)'

echo "== stack deploy failure stops later calls =="
for s in ${DEPLOY_SEQ}; do
  new_env
  FAIL_ON="--only ${s}" run_switch --apply
  if [[ ${RC} -ne 0 ]]; then ok "${s}: deploy failure exits non-zero"; else bad "${s}: deploy failure exits non-zero"; fi
  check "${s}: no later write call" no_calls_after "^deploy\\.sh .*--only ${s}"
done

echo "== resume after stopping at each step =="
for s in ${DELETE_SEQ}; do
  new_env
  FAIL_ON="$(FAIL_DEL "${s}")" run_switch --apply
  rerun_clean
  run_switch --apply
  eq "resume after delete of ${s}: exits 0" 0 "${RC}"
  want="$(echo "${DELETE_SEQ}" | tr ' ' '\n' | sed -n "/^${s}\$/,\$p" | tr '\n' ' ' | sed 's/ $//')"
  eq "resume after delete of ${s}: deletes only ${s} and later" "${want}" "$(delete_seq)"
  eq "resume after delete of ${s}: full redeploy" "${DEPLOY_SEQ}" "$(deploy_seq)"
  check "resume after delete of ${s}: no second snapshot" log_lacks 'create-db-snapshot'
done
for s in ${DEPLOY_SEQ}; do
  new_env
  FAIL_ON="--only ${s}" run_switch --apply
  rerun_clean
  run_switch --apply
  eq "resume after deploy of ${s}: exits 0" 0 "${RC}"
  want="$(echo "${DEPLOY_SEQ}" | tr ' ' '\n' | sed -n "/^${s}\$/,\$p" | tr '\n' ' ' | sed 's/ $//')"
  eq "resume after deploy of ${s}: deploys ${s} and later only" "${want}" "$(deploy_seq)"
  check "resume after deploy of ${s}: nothing deleted again" no_delete_stack
done
new_env
INPUT=$'prod\nno\n' run_switch --apply
if [[ ${RC} -ne 0 ]]; then ok "declined queue discard exits non-zero"; else bad "declined queue discard exits non-zero"; fi
check "declined queue discard: only 09, 07, 06 deleted" bash -c "[[ \"\$(grep -oE 'delete-stack --region [^ ]+ --stack-name ridenow-prod-[0-9]+-[a-z-]+' '${LOG}' | sed 's/.*ridenow-prod-//' | tr '\n' ' ')\" == '09-observability 07-eks-addons 06-eks-cluster ' ]]"
rerun_clean; run_switch --apply
eq "resume after declined discard exits 0" 0 "${RC}"
eq "resume after declined discard deletes 05, 04, 02" "05-messaging 04-data 02-network" "$(delete_seq)"
new_env
FAIL_ON="--phase prepare" run_switch --apply; r1=${RC}
rerun_clean; run_switch --apply
if [[ ${r1} -ne 0 && ${RC} -eq 0 ]]; then ok "resume after failed prepare"; else bad "resume after failed prepare" "run1=${r1} run2=${RC}"; fi
check "  prepare retried, stacks not redeployed" bash -c "grep -q -- '--phase prepare' '${LOG}' && ! grep -qE '^deploy\\.sh .*--only (02|04|05|06|07)-' '${LOG}'"
new_env
FAIL_ON="pg_restore --no-owner" run_switch --apply; r1=${RC}
check "failed restore: no service started, backup kept" bash -c "! grep -q -- '--phase services' '${LOG}' && ! grep -q 'execute-change-set' '${LOG}'"
rerun_clean; run_switch --apply
if [[ ${r1} -ne 0 && ${RC} -eq 0 ]]; then ok "resume after failed restore"; else bad "resume after failed restore" "run1=${r1} run2=${RC}"; fi
new_env
COUNT_MISMATCH=1 run_switch --apply; r1=${RC}
if [[ ${r1} -ne 0 ]]; then ok "row count difference exits non-zero"; else bad "row count difference exits non-zero"; fi
check "row count difference: no service started" log_lacks '--phase services'
check "row count difference: DIFF shown" grep -q DIFF "${OUT}"
rerun_clean; run_switch --apply
eq "resume after count difference (counts now equal) exits 0" 0 "${RC}"
new_env
FAIL_ON="--phase services" run_switch --apply; r1=${RC}
rerun_clean; run_switch --apply
if [[ ${r1} -ne 0 && ${RC} -eq 0 ]]; then ok "resume after failed services phase"; else bad "resume after failed services phase" "run1=${r1} run2=${RC}"; fi
check "  restore not repeated" log_lacks 'pg_restore --no-owner'

echo "== backup failures log no delete-stack =="
backup_case() { # <description> ; env assigned by caller
  if [[ ${RC} -ne 0 ]]; then ok "$1: exits non-zero"; else bad "$1: exits non-zero"; fi
  check "$1: no delete-stack" no_delete_stack
  check "$1: replicas restored" log_has 'kubectl .*scale deployment .*--replicas=2'
  check "$1: db-tools deleted" log_has 'kubectl .*delete pod db-tools'
}
new_env; FAIL_ON="create-db-snapshot" run_switch --apply; backup_case "snapshot create failure"
new_env; FAIL_ON="wait db-snapshot-available" run_switch --apply; backup_case "snapshot wait failure"
new_env; FAIL_ON="pg_dump" run_switch --apply; backup_case "dump failure"
new_env; FAIL_ON=".tmp/migration-backup" run_switch --apply; backup_case "upload failure"
new_env; CORRUPT_UPLOAD=1 run_switch --apply; backup_case "read-back sha256 mismatch"
new_env; FAIL_ON="switch-verify" run_switch --apply; backup_case "read-back download failure"
new_env; FAIL_ON="pg_restore --list" run_switch --apply; backup_case "pg_restore --list failure"
new_env; FAIL_ON="create-db-snapshot" run_switch --apply
check "snapshot failure: dump never attempted" log_lacks 'pg_dump'
new_env; FAIL_ON="pg_dump" run_switch --apply
check "dump failure: old instances kept (no delete-db-instance)" log_lacks 'delete-db-instance'
check "dump failure: snapshots were taken and are kept" log_has 'rds create-db-snapshot'

echo "== ALB that never disappears blocks every delete-stack =="
new_env
ALB_NEVER_GONE=1 FAST_CLOCK=1 run_switch --apply --wait-alb-minutes 1
if [[ ${RC} -ne 0 ]]; then ok "switch: stuck ALB exits non-zero"; else bad "switch: stuck ALB exits non-zero"; fi
check "switch: stuck ALB, no delete-stack" no_delete_stack
check "switch: stuck ALB, cluster cleanup not run" log_lacks 'cleanup-cluster.sh'
check "switch: stuck ALB, ARN printed" grep -q 'loadbalancer/app/ridenow-prod-alb' "${OUT}"
rerun_clean; run_switch --apply
eq "switch: resume once the ALB is gone exits 0" 0 "${RC}"
eq "switch: resume deletes all six" "${DELETE_SEQ}" "$(delete_seq)"
new_env
ALB_NEVER_GONE=1 FAST_CLOCK=1 run_teardown --apply
if [[ ${RC} -ne 0 ]]; then ok "teardown: stuck ALB exits non-zero"; else bad "teardown: stuck ALB exits non-zero"; fi
check "teardown: stuck ALB, no delete-stack" no_delete_stack
check "teardown: stuck ALB, no snapshot" log_lacks 'create-db-snapshot'

echo "== teardown.sh low-cost =="
new_env
run_teardown --apply
if [[ ${RC} -ne 0 ]]; then out_show; fi
eq "teardown apply exits 0" 0 "${RC}"
eq "teardown delete order" "${DELETE_SEQ}" "$(delete_seq)"
check "teardown names no 01, 03 or 08 write call" guarded_untouched
check "teardown: snapshot before the 04 delete" before 'rds create-db-snapshot' 'delete-stack .*04-data'
check "teardown: snapshot wait before the 04 delete" before 'rds wait db-snapshot-available' 'delete-stack .*04-data'
check "teardown: ALB wait before the first delete-stack" before 'elbv2 describe-load-balancers' 'delete-stack'
check "teardown: cleanup-cluster before the first delete-stack" before 'cleanup-cluster.sh' 'delete-stack'
check "teardown: snapshots cover all six instances" bash -c "[[ \$(grep -c 'rds create-db-snapshot' '${LOG}') -eq 6 ]]"
new_env
FAIL_ON="create-db-snapshot" run_teardown --apply
if [[ ${RC} -ne 0 ]]; then ok "teardown: snapshot create failure exits non-zero"; else bad "teardown: snapshot create failure exits non-zero"; fi
check "teardown: snapshot create failure, no delete-stack" no_delete_stack
new_env
FAIL_ON="wait db-snapshot-available" run_teardown --apply
if [[ ${RC} -ne 0 ]]; then ok "teardown: snapshot wait failure exits non-zero"; else bad "teardown: snapshot wait failure exits non-zero"; fi
check "teardown: snapshot wait failure, no delete-stack" no_delete_stack
for s in ${DELETE_SEQ}; do
  new_env
  FAIL_ON="wait stack-delete-complete --region ${REGION} --stack-name ridenow-prod-${s}" run_teardown --apply
  if [[ ${RC} -ne 0 ]]; then ok "teardown: ${s} failure exits non-zero"; else bad "teardown: ${s} failure exits non-zero"; fi
  want="$(echo "${DELETE_SEQ}" | tr ' ' '\n' | sed "/^${s}\$/q" | tr '\n' ' ' | sed 's/ $//')"
  eq "teardown: ${s} failure stops later deletes" "${want}" "$(delete_seq)"
done
new_env
INPUT=$'prod\nprod\n' run_teardown --apply --all
eq "teardown --all exits 0" 0 "${RC}"
eq "teardown --all delete order" "${DELETE_SEQ} 08-frontend 03-ecr 01-iam" "$(delete_seq)"
new_env
INPUT=$'prod\nno\n' run_teardown --apply --all
if [[ ${RC} -ne 0 ]]; then ok "teardown --all declined exits non-zero"; else bad "teardown --all declined exits non-zero"; fi
eq "teardown --all declined keeps 01, 03, 08" "${DELETE_SEQ}" "$(delete_seq)"

echo "== id or domain mismatch gives FAIL =="
for m in id domain; do
  new_env
  MISMATCH="${m}" run_switch --apply
  if [[ ${RC} -ne 0 ]]; then ok "${m} mismatch exits non-zero"; else bad "${m} mismatch exits non-zero"; fi
  key="Distribution$([[ ${m} == id ]] && echo Id || echo Domain)"
  check "${m} mismatch: report has FAIL ${key}" grep -q "FAIL  ${key}" "${OUT}"
  check "${m} mismatch: result FAIL" grep -qE 'Result *: FAIL' "${OUT}"
done

echo "== stack classification =="
classify() { # <status|absent> <created> -> prints state
  new_env
  local n=ridenow-prod-04-data
  if [[ "$1" == absent ]]; then rm -f "${FX}/stacks/${n}".*
  else echo "$1" > "${FX}/stacks/${n}.status"; echo "$2" > "${FX}/stacks/${n}.created"; fi
  ( export PATH="${STUBS}:${PATH}" FX LOG; source "${SB}/iac/scripts/lib/switch-lib.sh"; sl_stack_target_state "${n}" "2026-06-01T00:00:00Z" )
}
STARTED="2026-06-01T00:00:00Z"
BEFORE="2026-05-01T00:00:00.123456+00:00"; AFTER="2026-07-01T00:00:00.123456+00:00"
eq "absent -> ABSENT" ABSENT "$(classify absent)"
eq "CREATE_COMPLETE before startedAt -> OLD" OLD "$(classify CREATE_COMPLETE "${BEFORE}")"
eq "UPDATE_COMPLETE before startedAt -> OLD" OLD "$(classify UPDATE_COMPLETE "${BEFORE}")"
eq "CREATE_COMPLETE after startedAt -> RECREATED" RECREATED "$(classify CREATE_COMPLETE "${AFTER}")"
eq "ROLLBACK_COMPLETE -> FAILED" FAILED "$(classify ROLLBACK_COMPLETE "${AFTER}")"
eq "DELETE_FAILED -> FAILED" FAILED "$(classify DELETE_FAILED "${BEFORE}")"
eq "CREATE_FAILED -> FAILED" FAILED "$(classify CREATE_FAILED "${AFTER}")"
eq "UPDATE_ROLLBACK_FAILED -> FAILED" FAILED "$(classify UPDATE_ROLLBACK_FAILED "${AFTER}")"
eq "DELETE_IN_PROGRESS -> IN_PROGRESS" IN_PROGRESS "$(classify DELETE_IN_PROGRESS "${BEFORE}")"
eq "UPDATE_ROLLBACK_COMPLETE -> OTHER" OTHER "$(classify UPDATE_ROLLBACK_COMPLETE "${BEFORE}")"
eq "fraction-less offset timestamp parses" RECREATED "$(classify CREATE_COMPLETE "2026-07-01T00:00:00+00:00")"
step_done() { # <fn> <status|absent> <created>
  new_env
  local n=ridenow-prod-04-data
  if [[ "$2" == absent ]]; then rm -f "${FX}/stacks/${n}".*
  else echo "$2" > "${FX}/stacks/${n}.status"; echo "$3" > "${FX}/stacks/${n}.created"; fi
  ( export PATH="${STUBS}:${PATH}" FX LOG; source "${SB}/iac/scripts/lib/switch-lib.sh"; "$1" "${n}" "${STARTED}" ) && echo yes || echo no
}
eq "delete step done when absent" yes "$(step_done sl_delete_step_done absent)"
eq "delete step done when recreated" yes "$(step_done sl_delete_step_done CREATE_COMPLETE "${AFTER}")"
eq "delete step not done for the old stack" no "$(step_done sl_delete_step_done CREATE_COMPLETE "${BEFORE}")"
eq "delete step not done for DELETE_FAILED" no "$(step_done sl_delete_step_done DELETE_FAILED "${BEFORE}")"
eq "redeploy step done only when recreated" yes "$(step_done sl_redeploy_step_done CREATE_COMPLETE "${AFTER}")"
eq "redeploy step not done when absent" no "$(step_done sl_redeploy_step_done absent)"
eq "redeploy step not done for ROLLBACK_COMPLETE" no "$(step_done sl_redeploy_step_done ROLLBACK_COMPLETE "${AFTER}")"
# a failed classification inside the switch: preflight and phases refuse
new_env
echo ROLLBACK_COMPLETE > "${FX}/stacks/ridenow-prod-05-messaging.status"
run_switch --apply
if [[ ${RC} -ne 0 ]]; then ok "switch refuses a ROLLBACK_COMPLETE stack"; else bad "switch refuses a ROLLBACK_COMPLETE stack"; fi
check "  nothing written" no_delete_stack
new_env
echo DELETE_FAILED > "${FX}/stacks/ridenow-prod-05-messaging.status"
run_switch --apply
if [[ ${RC} -ne 0 ]]; then ok "switch refuses a DELETE_FAILED stack"; else bad "switch refuses a DELETE_FAILED stack"; fi
new_env
echo UPDATE_ROLLBACK_FAILED > "${FX}/stacks/ridenow-prod-08-frontend.status"
run_switch --apply
if [[ ${RC} -ne 0 ]]; then ok "switch refuses an unhealthy unchanged stack"; else bad "switch refuses an unhealthy unchanged stack"; fi
check "  nothing written to the stacks" no_delete_stack

echo "== snapshot_instances =="
new_env
snaps="$( export PATH="${STUBS}:${PATH}" FX LOG; source "${SB}/iac/scripts/lib/switch-lib.sh"; snapshot_instances pre a b 2>/dev/null )"
eq "snapshot_instances prints one id per instance" 2 "$(grep -c . <<<"${snaps}")"
check "snapshot_instances creates both, then waits" bash -c "[[ \$(grep -c 'rds create-db-snapshot' '${LOG}') -eq 2 ]] && [[ \$(grep -c 'rds wait db-snapshot-available' '${LOG}') -eq 2 ]]"
check "snapshot_instances never deletes an instance" log_lacks 'delete-db-instance'
if ( export PATH="${STUBS}:${PATH}" FX LOG; source "${SB}/iac/scripts/lib/switch-lib.sh"; snapshot_instances pre >/dev/null 2>&1 ); then bad "snapshot_instances with no instance fails"; else ok "snapshot_instances with no instance fails"; fi

echo
echo "Passed: ${PASS}   Failed: ${FAILS}"
[[ ${FAILS} -eq 0 ]]
