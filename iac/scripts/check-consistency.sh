#!/usr/bin/env bash
#
# check-consistency.sh - static checks that the CloudFormation stacks, the k8s
# manifests, the params files and the guides all describe the same system.
#
# It needs only bash, grep, sed and awk (cfn-lint is used when installed). It
# calls no AWS API and changes nothing, so it is safe to run anywhere, and
# cheap enough to run before every deploy.
#
# Checks:
#   1. cfn-lint passes on every stack (skipped with a warning if not installed)
#   2. every <PLACEHOLDER> in iac/k8s has a source: a stack export or a known
#      deploy-time value
#   3. every *-db-credentials secret a Deployment reads has an ExternalSecret
#   4. one RDS instance per ExternalSecret, and every database name a manifest
#      connects to is created by stack 04
#   5. every service directory (pom.xml) has a manifest image and an ECR repo
#   6. every Ingress backend is a deployed service
#   7. every params file covers every stack
#   8. the guides do not link to the renamed 07-later-* / 08-later-* files
#   9. low-cost profile (needs python3 + PyYAML): low-cost.json keys are declared
#      parameters within AllowedValues, 01/03/08 entries equal prod.json, default
#      templates keep their logical ids and exports (vs git HEAD), and the
#      processed low-cost and default templates have the expected resources
#  10. rendered manifests (prod vs low-cost, needs python3 + PyYAML): env_vars_match
#      (env names, datasource database, username, password secretKeyRef), low-cost
#      replicas 1, HPA 1 to 2, ADOT minAvailable 0, requests <= 250m / 512Mi, diffs
#      limited to the transform lines and DB host; kubectl apply --dry-run=client
#      when kubectl is installed
#
# Usage: ./iac/scripts/check-consistency.sh        (from anywhere)
# Exit code: 0 when all checks pass, 1 otherwise.
#
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IAC_DIR="$(dirname "${SCRIPT_DIR}")"
ROOT="$(dirname "${IAC_DIR}")"
STACKS="${IAC_DIR}/stacks"
K8S="${IAC_DIR}/k8s"
PARAMS="${IAC_DIR}/params"

FAILS=0
fail() { echo "  FAIL: $*"; FAILS=$((FAILS + 1)); }
ok()   { echo "  ok:   $*"; }
head_() { echo; echo "[$1] $2"; }

# SNAKE_CASE -> PascalCase (TRIP_SERVICE -> TripService).
pascal() {
  echo "$1" | awk -F'_' '{ for (i = 1; i <= NF; i++) printf "%s%s", toupper(substr($i,1,1)), tolower(substr($i,2)); print "" }'
}

# Every cross-stack export, as "<layer>-<Name>" (for example data-UserDbEndpoint).
EXPORTS="$(grep -hoE 'ridenow-\$\{Environment\}-[a-z]+-[A-Za-z]+"' "${STACKS}"/*.yaml \
  | sed -E 's/^ridenow-\$\{Environment\}-//; s/"$//' | sort -u)"
has_export() { echo "${EXPORTS}" | grep -qx "$1"; }

# ---------------------------------------------------------------- 1. cfn-lint
head_ 1 "cfn-lint on every stack (includes 02, 04, 05, 06 and 09)"
if command -v cfn-lint >/dev/null 2>&1; then
  if cfn-lint "${STACKS}"/*.yaml; then ok "cfn-lint clean"; else fail "cfn-lint reported problems"; fi
else
  echo "  WARN: cfn-lint is not installed, so stacks 02, 04, 05, 06 and 09 were NOT linted (pip install cfn-lint)"
fi

# --------------------------------------------------------- 2. placeholder sources
head_ 2 "k8s placeholders have a source"
# Values the operator supplies at deploy time, not exported by a stack.
DEPLOY_TIME="ACCOUNT_ID REGION IMAGE_TAG ENV APP_ORIGIN ADOT_COLLECTOR_TAG"
PLACEHOLDERS="$(grep -hoE '<[A-Z][A-Z0-9_]+>' "${K8S}"/*.yaml | tr -d '<>' | sort -u)"
for p in ${PLACEHOLDERS}; do
  if echo " ${DEPLOY_TIME} " | grep -q " ${p} "; then continue; fi
  case "${p}" in
    REDIS_ENDPOINT)        want="messaging-RedisPrimaryEndpoint" ;;
    NOTIFICATIONS_QUEUE_URL) want="messaging-NotificationQueueUrl" ;;
    *_DB_ENDPOINT)         want="data-$(pascal "${p%_DB_ENDPOINT}")DbEndpoint" ;;
    SHARED_MASTER_SECRET_ARN) want="data-SharedDbMasterSecretArn" ;;
    *_SECRET_ARN)          want="data-$(pascal "${p%_SECRET_ARN}")DbSecretArn" ;;
    *_QUEUE_URL)           want="messaging-$(pascal "${p%_QUEUE_URL}")QueueUrl" ;;
    *_ROLE_ARN)            want="eks-$(pascal "${p%_ROLE_ARN}")RoleArn" ;;
    *)                     want="" ;;
  esac
  if [[ -z "${want}" ]]; then
    fail "<${p}> is not a known deploy-time value and has no export mapping"
  elif has_export "${want}"; then
    ok "<${p}> -> ${want}"
  else
    fail "<${p}> expects export '${want}', which no stack defines"
  fi
done

# ------------------------------------------------- 3. secrets <-> ExternalSecrets
head_ 3 "db-credentials secrets have an ExternalSecret"
DEFINED="$(grep -E '^  name: [a-z-]+-db-credentials$' "${K8S}/10-external-secrets.yaml" | awk '{print $2}' | sort -u)"
USED="$(grep -hE '^\s+name: [a-z-]+-db-credentials$' "${K8S}"/2*.yaml | awk '{print $2}' | sort -u)"
for s in ${USED}; do
  if echo "${DEFINED}" | grep -qx "${s}"; then ok "${s}"; else fail "${s} is read by a Deployment but has no ExternalSecret"; fi
done
for s in ${DEFINED}; do
  if ! echo "${USED}" | grep -qx "${s}"; then fail "${s} has an ExternalSecret but no Deployment reads it"; fi
done

# ------------------------------------------------------------- 4. databases
head_ 4 "RDS instances match services and database names"
# Per-service instances only; the shared instance (Condition: SharedOn) is checked in section 9.
RDS_COUNT="$(grep -A1 'Type: AWS::RDS::DBInstance' "${STACKS}/04-data.yaml" | grep -c 'Condition: PerServiceOn')"
SECRET_COUNT="$(echo "${DEFINED}" | grep -c .)"
if [[ "${RDS_COUNT}" -eq "${SECRET_COUNT}" ]]; then
  ok "${RDS_COUNT} RDS instances, ${SECRET_COUNT} ExternalSecrets"
else
  fail "04-data has ${RDS_COUNT} RDS instances but 10-external-secrets has ${SECRET_COUNT} ExternalSecrets"
fi
DBNAMES="$(grep -E '^\s+DBName: ' "${STACKS}/04-data.yaml" | awk '{print $2}' | sort -u)"
for n in $(grep -hoE ':5432/[a-z_]+' "${K8S}"/2*.yaml | sed 's|:5432/||' | sort -u); do
  if echo "${DBNAMES}" | grep -qx "${n}"; then ok "database ${n}"; else fail "manifest connects to database '${n}' that 04-data does not create"; fi
done

# ------------------------------------------------- 5. services, images, repos
head_ 5 "every service has a manifest image and an ECR repo"
for d in "${ROOT}"/*/; do
  svc="$(basename "${d}")"
  [[ -f "${d}pom.xml" ]] || continue
  img_ok=0; repo_ok=0
  grep -qE "ridenow/${svc}:" "${K8S}"/*.yaml && img_ok=1
  grep -qE "RepositoryName: ridenow/${svc}\$" "${STACKS}/03-ecr.yaml" && repo_ok=1
  if [[ ${img_ok} -eq 1 && ${repo_ok} -eq 1 ]]; then ok "${svc}"; else
    [[ ${img_ok} -eq 0 ]] && fail "${svc}: no ridenow/${svc} image in iac/k8s"
    [[ ${repo_ok} -eq 0 ]] && fail "${svc}: no ECR repo ridenow/${svc} in 03-ecr"
  fi
done

# ------------------------------------------------------------- 6. ingress
head_ 6 "Ingress backends are deployed services"
for b in $(grep -E '^\s+name: [a-z-]+$' "${K8S}/30-ingress.yaml" | awk '{print $2}' | grep -vE '^ridenow$' | sort -u); do
  if grep -qE "ridenow/${b}:" "${K8S}"/*.yaml; then ok "${b}"; else fail "Ingress routes to '${b}' but no manifest deploys it"; fi
done

# ------------------------------------------------------------- 7. params
head_ 7 "params files cover every stack"
for f in "${PARAMS}"/*.json; do
  for layer in 01-iam 02-network 03-ecr 04-data 05-messaging 06-eks-cluster 07-eks-addons 08-frontend; do
    grep -q "\"${layer}\"" "${f}" || fail "$(basename "${f}") has no \"${layer}\" block"
  done
done
[[ ${FAILS} -eq 0 ]] && ok "all params files list all 8 stacks"

# ------------------------------------------------------------- 8. stale links
head_ 8 "no links to the renamed guides"
STALE="$(grep -rnE '0[78]-later-' "${ROOT}/guides" "${ROOT}/docs" "${ROOT}/iac" "${ROOT}/README.md" 2>/dev/null | grep -v 'check-consistency.sh' || true)"
if [[ -z "${STALE}" ]]; then ok "no 07-later-/08-later- references"; else echo "${STALE}"; fail "stale guide links (see above)"; fi

# ------------------------------------------------- 9. low-cost profile checks
head_ 9 "low-cost profile: params, prod equivalence and processed templates"
if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
  if python3 - "${ROOT}" <<'PYEOF'
import json, os, subprocess, sys
import yaml

ROOT = sys.argv[1]
STACKS = os.path.join(ROOT, "iac", "stacks")
PARAMS = os.path.join(ROOT, "iac", "params")
LAYERS = ["02-network", "04-data", "05-messaging", "06-eks-cluster", "09-observability"]
fails = 0

def fail(msg):
    global fails
    fails += 1
    print("  FAIL: " + msg)

def ok(msg):
    print("  ok:   " + msg)

def check(c, msg):
    ok(msg) if c else fail(msg)

class Loader(yaml.SafeLoader):
    pass

def _tag(loader, suffix, node):
    if isinstance(node, yaml.ScalarNode):
        val = loader.construct_scalar(node)
    elif isinstance(node, yaml.SequenceNode):
        val = loader.construct_sequence(node, deep=True)
    else:
        val = loader.construct_mapping(node, deep=True)
    if suffix == "Condition":
        return {"Condition": val}
    if suffix == "GetAtt" and isinstance(val, str):
        val = val.split(".", 1)
    return {("Ref" if suffix == "Ref" else "Fn::" + suffix): val}

Loader.add_multi_constructor("!", _tag)

def parse(text):
    return yaml.load(text, Loader=Loader)

def load_current(layer):
    with open(os.path.join(STACKS, layer + ".yaml"), encoding="utf-8") as f:
        return parse(f.read())

def load_head(layer):
    r = subprocess.run(["git", "show", "HEAD:iac/stacks/%s.yaml" % layer],
                       cwd=ROOT, capture_output=True, text=True)
    return parse(r.stdout) if r.returncode == 0 else None

class _NoValue:
    pass
NOVALUE = _NoValue()

def cond(c, params, conds):
    if isinstance(c, dict):
        if "Fn::Equals" in c:
            a, b = c["Fn::Equals"]
            return str(res(a, params, conds)) == str(res(b, params, conds))
        if "Fn::Not" in c:
            return not cond(c["Fn::Not"][0], params, conds)
        if "Fn::And" in c:
            return all(cond(x, params, conds) for x in c["Fn::And"])
        if "Fn::Or" in c:
            return any(cond(x, params, conds) for x in c["Fn::Or"])
        if "Condition" in c:
            return cond(conds[c["Condition"]], params, conds)
    return bool(c)

def res(v, params, conds):
    """Resolve Ref-to-parameter and Fn::If; leave other intrinsics alone."""
    if isinstance(v, dict):
        if set(v) == {"Ref"}:
            if v["Ref"] == "AWS::NoValue":
                return NOVALUE
            if v["Ref"] in params:
                return params[v["Ref"]]
        if set(v) == {"Fn::If"}:
            name, a, b = v["Fn::If"]
            return res(a if cond(conds[name], params, conds) else b, params, conds)
        out = {}
        for k, x in v.items():
            r = res(x, params, conds)
            if r is not NOVALUE:
                out[k] = r
        return out
    if isinstance(v, list):
        return [x for x in (res(i, params, conds) for i in v) if x is not NOVALUE]
    return v

def subst(v, var, item):
    if isinstance(v, str):
        return v.replace("${%s}" % var, item)
    if isinstance(v, dict):
        return {subst(k, var, item): subst(x, var, item) for k, x in v.items()}
    if isinstance(v, list):
        return [subst(i, var, item) for i in v]
    return v

def process(tpl, overrides):
    """Return (resources, outputs) after applying parameters, conditions and ForEach."""
    params = {k: v.get("Default") for k, v in (tpl.get("Parameters") or {}).items()}
    params.update(overrides)
    for k in list(params):
        if isinstance(params[k], (int, float)) and not isinstance(params[k], bool):
            params[k] = str(params[k])
    conds = tpl.get("Conditions") or {}
    resources = {}
    for name, body in (tpl.get("Resources") or {}).items():
        if name.startswith("Fn::ForEach::"):
            var, coll, template = body
            coll = res(coll, params, conds)
            if isinstance(coll, str):
                coll = [s.strip() for s in coll.split(",")]
            for item in coll:
                for n, b in template.items():
                    resources[subst(n, var, item)] = subst(b, var, item)
        else:
            resources[name] = body
    live = {}
    for n, b in resources.items():
        c = b.get("Condition")
        if c is None or cond(conds[c], params, conds):
            live[n] = res(b, params, conds)
    outputs = {}
    for n, b in (tpl.get("Outputs") or {}).items():
        c = b.get("Condition")
        if c is None or cond(conds[c], params, conds):
            outputs[n] = b
    return live, outputs

def export_names(outputs):
    return {json.dumps(b["Export"]["Name"], sort_keys=True)
            for b in outputs.values() if (b.get("Export") or {}).get("Name") is not None}

def of_type(resources, t):
    return {n: b for n, b in resources.items() if b.get("Type") == t}

def s(v):
    return str(v).lower()

with open(os.path.join(PARAMS, "low-cost.json"), encoding="utf-8-sig") as f:
    low = json.load(f)
with open(os.path.join(PARAMS, "prod.json"), encoding="utf-8-sig") as f:
    prod = json.load(f)

# ---- a. low-cost.json keys are declared parameters within AllowedValues
for layer, values in low.items():
    if layer in ("profile", "k8s"):
        continue
    if not os.path.isfile(os.path.join(STACKS, layer + ".yaml")):
        fail("low-cost.json has block '%s' with no stack template" % layer)
        continue
    declared = load_current(layer).get("Parameters") or {}
    bad = 0
    for k, v in values.items():
        if k not in declared:
            fail("low-cost.json %s.%s is not a parameter of %s.yaml" % (layer, k, layer)); bad += 1
            continue
        allowed = declared[k].get("AllowedValues")
        if allowed is not None and str(v) not in [str(a) for a in allowed]:
            fail("low-cost.json %s.%s=%r is not in AllowedValues %s" % (layer, k, v, allowed)); bad += 1
    if not bad:
        ok("%s: every low-cost key is a declared parameter within AllowedValues" % layer)

# ---- b. unchanged layers equal prod.json
for layer in ("01-iam", "03-ecr", "08-frontend"):
    check(low.get(layer) == prod.get(layer), "%s entry is identical in low-cost.json and prod.json" % layer)

# ---- c. defaults keep logical ids, types and export names (against git HEAD)
for layer in LAYERS:
    old = load_head(layer)
    if old is None:
        print("  warn: no git HEAD version of %s.yaml, skipping id comparison" % layer)
        continue
    cur = load_current(layer)
    # Switch optional features on so the comparison covers their resources too.
    on = {k: "true" for k in (cur.get("Parameters") or {}) if k.startswith("Enable")}
    new_res, new_out = process(cur, on)
    old_res, old_out = process(old, on)
    bad = 0
    for n, b in old_res.items():
        if n not in new_res:
            fail("%s: logical id %s is missing with default parameters" % (layer, n)); bad += 1
        elif new_res[n].get("Type") != b.get("Type"):
            fail("%s: logical id %s changed type" % (layer, n)); bad += 1
    for e in sorted(export_names(old_out) - export_names(new_out)):
        fail("%s: export %s is gone with default parameters" % (layer, e)); bad += 1
    if not bad:
        ok("%s: %d logical ids and %d exports unchanged with defaults" % (layer, len(old_res), len(export_names(old_out))))

# ---- d. processed templates
d02, _ = process(load_current("02-network"), {})
check(len(of_type(d02, "AWS::EC2::NatGateway")) == 2, "defaults: two NAT gateways")
d04, _ = process(load_current("04-data"), {})
check(len(of_type(d04, "AWS::RDS::DBInstance")) == 6, "defaults: six RDS instances")

l02, _ = process(load_current("02-network"), low["02-network"])
check(len(of_type(l02, "AWS::EC2::NatGateway")) == 1 and len(of_type(l02, "AWS::EC2::EIP")) == 1,
      "low-cost: one NAT gateway and one EIP")

l04, _ = process(load_current("04-data"), low["04-data"])
dbs = of_type(l04, "AWS::RDS::DBInstance")
check(len(dbs) == 1, "low-cost: one RDS instance")
for n, b in dbs.items():
    p = b.get("Properties", {})
    check(s(p.get("MultiAZ")) == "false", "low-cost: %s MultiAZ false" % n)
    check(str(p.get("BackupRetentionPeriod")) == "7", "low-cost: %s backup retention 7 days" % n)
    check(b.get("DeletionPolicy") == "Snapshot", "low-cost: %s DeletionPolicy Snapshot" % n)

l05, _ = process(load_current("05-messaging"), low["05-messaging"])
rgs = of_type(l05, "AWS::ElastiCache::ReplicationGroup")
check(len(rgs) == 1 and all(str(b["Properties"].get("NumCacheClusters")) == "1" for b in rgs.values()),
      "low-cost: Redis NumCacheClusters 1")
for n, b in rgs.items():
    p = b["Properties"]
    check(s(p.get("MultiAZEnabled")) == "false", "low-cost: %s MultiAZEnabled false" % n)
    if "AutomaticFailoverEnabled" in p:
        check(s(p["AutomaticFailoverEnabled"]) == "false", "low-cost: %s automatic failover off" % n)

l06, _ = process(load_current("06-eks-cluster"), low["06-eks-cluster"])
profiles = of_type(l06, "AWS::EKS::FargateProfile")
check(len(profiles) > 0 and all(isinstance(b["Properties"].get("Subnets"), list) and len(b["Properties"]["Subnets"]) == 1
                                for b in profiles.values()),
      "low-cost: every Fargate profile has one subnet (%d profiles)" % len(profiles))
for n, b in of_type(l06, "AWS::EKS::Cluster").items():
    types = sorted(t.get("Type") for t in b["Properties"]["Logging"]["ClusterLogging"]["EnabledTypes"])
    check(types == ["api", "audit"], "low-cost: control-plane log types are api and audit")
for n, b in of_type(l06, "AWS::Logs::LogGroup").items():
    check(str(b["Properties"].get("RetentionInDays")) == "7", "low-cost: 06 %s retention 7" % n)

l09, _ = process(load_current("09-observability"), low["09-observability"])
for n, b in of_type(l09, "AWS::Logs::LogGroup").items():
    check(str(b["Properties"].get("RetentionInDays")) == "7", "low-cost: 09 %s retention 7" % n)
alarms = of_type(l09, "AWS::CloudWatch::Alarm")
shared = [n for n in alarms if n.startswith("SharedDb")]
per_svc = [n for n in alarms if n.startswith("DbCpuAlarm") or n.startswith("DbFreeStorageAlarm")]
check(len(shared) == 2, "low-cost: two shared DB alarms (%s)" % ", ".join(sorted(shared)))
check(not per_svc, "low-cost: no per-service DB alarms")

sys.exit(1 if fails else 0)
PYEOF
  then ok "low-cost profile checks passed"; else fail "low-cost profile checks reported problems"; fi
else
  fail "python3 with PyYAML is required for the low-cost profile checks"
fi

# ------------------------------------------------- 10. rendered manifests
head_ 10 "rendered manifests: env_vars_match, low-cost scaling and requests, kubectl dry run"
# Same render as deploy-and-test.sh step 7: placeholders first, then the optional .k8s
# transform (replicas, HPA bounds, ADOT minAvailable) taken from the params file.
# Placeholder values are dummies: only the shape of the output is checked.
RENDER_MANIFESTS="15-adot-collector 20-user-service 21-driver-service 22-trip-service 23-payment-service 24-matching-service 25-notification-worker 26-realtime-gateway"
if command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
  mkdir -p "${ROOT}/.tmp"
  RDIR="$(mktemp -d "${ROOT}/.tmp/render.XXXXXX")"
  trap 'rm -rf "${RDIR}"' EXIT
  # Prints "key:field:value" for each .k8s entry of a params file, nothing when there is no block.
  k8s_pairs() {
    python3 - "$1" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8-sig")).get("k8s")
if d is not None:
    for key, field in (("replicas", "replicas"), ("hpaMin", "minReplicas"), ("hpaMax", "maxReplicas"), ("pdbMinAvailable", "minAvailable")):
        v = str(d.get(key, ""))
        if not v.isdigit():
            print("BAD:%s:%s" % (key, v)); sys.exit(0)
        print("%s:%s:%s" % (key, field, v))
PYEOF
  }
  render_profile() { # <profile> <params file> <db host mode: per-service|shared>
    local profile="$1" pfile="$2" mode="$3" m svc host line key field val
    local seds=() dbseds=()
    mkdir -p "${RDIR}/${profile}"
    while IFS=: read -r key field val; do
      [[ -n "${key}" ]] || continue
      if [[ "${key}" == "BAD" ]]; then fail "${pfile}: .k8s.${field} must be a non-negative integer (got '${val}')"; return 1; fi
      seds+=(-e "s|^  ${field}: [0-9]+\$|  ${field}: ${val}|")
    done < <(k8s_pairs "${pfile}")
    for m in ${RENDER_MANIFESTS}; do
      svc="${m#*-}"; dbseds=()
      for host in $(grep -hoE '<[A-Z]+_DB_ENDPOINT>' "${K8S}/${m}.yaml" | sort -u); do
        if [[ "${mode}" == shared ]]; then dbseds+=(-e "s|${host}|shared-db.example.internal|g"); else dbseds+=(-e "s|${host}|${svc}-db.example.internal|g"); fi
      done
      dbseds+=(-e 's|<[A-Z][A-Z0-9_]*>|dummy|g')
      if [[ ${#seds[@]} -gt 0 ]]; then
        sed "${dbseds[@]}" "${K8S}/${m}.yaml" | sed -E "${seds[@]}" > "${RDIR}/${profile}/${m}.yaml"
      else
        sed "${dbseds[@]}" "${K8S}/${m}.yaml" > "${RDIR}/${profile}/${m}.yaml"
      fi
      line="$(grep -vE '^\s*#' "${RDIR}/${profile}/${m}.yaml" | grep -oE '<[A-Z_]+>' | sort -u | tr '\n' ' ' || true)"
      [[ -z "${line}" ]] || fail "${profile}: ${m}.yaml still has placeholders: ${line}"
    done
  }
  render_profile prod "${PARAMS}/prod.json" per-service
  render_profile low "${PARAMS}/low-cost.json" shared
  if python3 - "${RDIR}" "${RENDER_MANIFESTS}" <<'PYEOF'
import os, re, sys
import yaml

rdir, manifests = sys.argv[1], sys.argv[2].split()
fails = 0

def fail(msg):
    global fails
    fails += 1
    print("  FAIL: " + msg)

def ok(msg):
    print("  ok:   " + msg)

def read(profile, m):
    with open(os.path.join(rdir, profile, m + ".yaml"), encoding="utf-8") as f:
        return f.read()

def docs(text):
    return [d for d in yaml.safe_load_all(text) if d]

def env_of(c):
    return {e["name"]: e for e in (c.get("env") or [])}

def cpu_m(v):
    v = str(v)
    return float(v[:-1]) if v.endswith("m") else float(v) * 1000

def mem_mi(v):
    v = str(v)
    for suf, mult in (("Gi", 1024), ("Mi", 1), ("Ki", 1 / 1024)):
        if v.endswith(suf):
            return float(v[:-2]) * mult
    return float(v) / (1024 * 1024)

SCALE = re.compile(r"^  (replicas|minReplicas|maxReplicas|minAvailable): [0-9]+$")
HOSTS = re.compile(r"[a-z-]+-db\.example\.internal")
JDBC = re.compile(r"(jdbc:postgresql://)[^:/]+(:5432/)")

for m in manifests:
    prod_t, low_t = read("prod", m), read("low", m)

    # ---- env_vars_match: names, SPRING_DATASOURCE_URL database, username, password secretKeyRef
    prod_d = [d for d in docs(prod_t) if d.get("kind") == "Deployment"]
    low_d = [d for d in docs(low_t) if d.get("kind") == "Deployment"]
    bad = 0
    if len(prod_d) != len(low_d):
        fail("%s: Deployment count differs between profiles" % m); continue
    for pd, ld in zip(prod_d, low_d):
        pcs = pd["spec"]["template"]["spec"]["containers"]
        lcs = ld["spec"]["template"]["spec"]["containers"]
        for pc, lc in zip(pcs, lcs):
            pe, le = env_of(pc), env_of(lc)
            if list(pe) != list(le):
                fail("%s/%s: env names differ between profiles: %s" % (m, pc["name"], sorted(set(pe) ^ set(le)))); bad += 1
            for k in ("SPRING_DATASOURCE_URL", "SPRING_DATASOURCE_USERNAME", "SPRING_DATASOURCE_PASSWORD"):
                if (k in pe) != (k in le):
                    fail("%s/%s: %s present in only one profile" % (m, pc["name"], k)); bad += 1
                    continue
                if k not in pe:
                    continue
                if k == "SPRING_DATASOURCE_URL":
                    pv, lv = pe[k].get("value", ""), le[k].get("value", "")
                    if pv.rsplit("/", 1)[-1] != lv.rsplit("/", 1)[-1]:
                        fail("%s/%s: database name differs: %s vs %s" % (m, pc["name"], pv, lv)); bad += 1
                else:
                    pv = pe[k].get("valueFrom", {}).get("secretKeyRef", pe[k].get("value"))
                    lv = le[k].get("valueFrom", {}).get("secretKeyRef", le[k].get("value"))
                    if pv != lv:
                        fail("%s/%s: %s differs: %s vs %s" % (m, pc["name"], k, pv, lv)); bad += 1
                    if k == "SPRING_DATASOURCE_PASSWORD" and not isinstance(pv, dict):
                        fail("%s/%s: %s is not a secretKeyRef" % (m, pc["name"], k)); bad += 1
    if not bad:
        ok("%s: env names, database name, username and password secretKeyRef match prod" % m)

    # ---- differences limited to the transform lines and the DB endpoint host
    pl, ll = prod_t.splitlines(), low_t.splitlines()
    if len(pl) != len(ll):
        fail("%s: line count differs between profiles (%d vs %d)" % (m, len(pl), len(ll)))
    else:
        bad = 0
        for i, (a, b) in enumerate(zip(pl, ll), 1):
            if a == b:
                continue
            if SCALE.match(a) and SCALE.match(b) and a.split(":")[0] == b.split(":")[0]:
                continue
            if HOSTS.sub("HOST", a) == HOSTS.sub("HOST", b) and a.lstrip().startswith("#"):
                continue
            if JDBC.search(a) and JDBC.sub(r"\1HOST\2", a) == JDBC.sub(r"\1HOST\2", b):
                continue
            fail("%s line %d differs outside the transform and DB host: %r vs %r" % (m, i, a.strip(), b.strip())); bad += 1
        if not bad:
            ok("%s: prod and low-cost differ only in transform lines and DB host" % m)

    # ---- low-cost assertions
    bad = 0
    for d in docs(low_t):
        kind, name = d.get("kind"), d.get("metadata", {}).get("name")
        if kind == "Deployment":
            r = d["spec"].get("replicas")
            if r != 1:
                fail("%s: Deployment %s replicas is %s, want 1" % (m, name, r)); bad += 1
            for c in d["spec"]["template"]["spec"]["containers"]:
                req = (c.get("resources") or {}).get("requests") or {}
                if "cpu" in req and cpu_m(req["cpu"]) > 250:
                    fail("%s: %s/%s cpu request %s is above 250m" % (m, name, c["name"], req["cpu"])); bad += 1
                if "memory" in req and mem_mi(req["memory"]) > 512:
                    fail("%s: %s/%s memory request %s is above 512Mi" % (m, name, c["name"], req["memory"])); bad += 1
        elif kind == "HorizontalPodAutoscaler":
            lo, hi = d["spec"].get("minReplicas"), d["spec"].get("maxReplicas")
            if (lo, hi) != (1, 2):
                fail("%s: HPA %s is %s to %s, want 1 to 2" % (m, name, lo, hi)); bad += 1
        elif kind == "PodDisruptionBudget" and m.startswith("15-"):
            if d["spec"].get("minAvailable") != 0:
                fail("%s: PDB %s minAvailable is %s, want 0" % (m, name, d["spec"].get("minAvailable"))); bad += 1
    if not bad:
        ok("%s: low-cost replicas 1, HPA 1 to 2, ADOT minAvailable 0, requests within 250m and 512Mi" % m)

# ADOT must actually carry a PDB, or the minAvailable check above proves nothing.
if not any(d.get("kind") == "PodDisruptionBudget" for d in docs(read("low", "15-adot-collector"))):
    fail("15-adot-collector has no PodDisruptionBudget to check")

sys.exit(1 if fails else 0)
PYEOF
  then ok "rendered manifest checks passed"; else fail "rendered manifest checks reported problems"; fi

  if command -v kubectl >/dev/null 2>&1; then
    DRY_FAIL=0
    for f in "${RDIR}"/low/*.yaml; do
      if out="$(kubectl apply --dry-run=client --validate=false -f "${f}" 2>&1)"; then
        ok "kubectl dry run: $(basename "${f}")"
      elif grep -qiE 'unable to connect|connection refused|no configuration|dial tcp|i/o timeout|Unable to recognize|getting credentials|Couldn.t get current server' <<<"${out}"; then
        echo "  WARN: kubectl dry run needs a reachable API server for discovery; skipped ($(basename "${f}"))"; DRY_FAIL=-1; break
      else
        fail "kubectl dry run rejected $(basename "${f}"): ${out}"
      fi
    done
  else
    echo "  WARN: kubectl is not installed, so the rendered manifests were NOT dry-run (skipped)"
  fi
else
  fail "python3 with PyYAML is required for the rendered manifest checks"
fi
echo
if [[ ${FAILS} -eq 0 ]]; then
  echo "All checks passed."
  exit 0
fi
echo "${FAILS} check(s) failed."
exit 1
