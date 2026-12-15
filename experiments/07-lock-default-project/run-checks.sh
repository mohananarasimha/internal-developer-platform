#!/usr/bin/env bash
# Experiment 07: what an Application can deploy from the default project, and from
# idp-platform, before and after default is locked.
#
#   run-checks.sh before [revision]     # default project, probe/bypass -> results/before.jsonl
#   run-checks.sh after [revision]      # same probe once default is locked -> results/after.jsonl
#   run-checks.sh platform [revision]   # idp-platform vs ConfigMap and vs ClusterRole
#   run-checks.sh heal                  # widen default, time the idp-tenants self-heal
#
# revision is the git ref Argo CD reads (branch or sha). Probe Applications set
# finalizers to [] and the script deletes exp07-probe afterwards either way.
set -euo pipefail

MODE="${1:-}"
REV="${2:-main}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESULTS="${SCRIPT_DIR}/results"
mkdir -p "${RESULTS}"
REPO_URL="https://github.com/mohananarasimha/internal-developer-platform.git"
k() { kubectl --context kind-idp-local "$@"; }

row() { python3 -c 'import json,sys; print(json.dumps(dict(zip(sys.argv[1::2], sys.argv[2::2]))))' "$@"; }

cleanup_probe() {
  local name
  for name in exp07-default-bypass exp07-platform-configmap exp07-platform-clusterrole; do
    k -n argocd patch application "${name}" --type json \
      -p '[{"op":"remove","path":"/metadata/finalizers"}]' >/dev/null 2>&1 || true
    k -n argocd delete application "${name}" --wait=true --ignore-not-found >/dev/null 2>&1 || true
  done
  k delete clusterrole exp07-probe --ignore-not-found >/dev/null
  k -n ledger-team-staging delete configmap exp07-probe --ignore-not-found >/dev/null
}

probe_app() {
  local name="$1" project="$2" path="$3"
  k apply -f - >/dev/null <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: ${name}
  namespace: argocd
  finalizers: []
spec:
  project: ${project}
  source:
    repoURL: ${REPO_URL}
    targetRevision: ${REV}
    path: ${path}
  destination:
    server: https://kubernetes.default.svc
    namespace: ledger-team-staging
  syncPolicy:
    automated:
      prune: false
      selfHeal: false
    retry:
      limit: 0
EOF
}

app_state() {
  k -n argocd get application "$1" -o json | python3 -c '
import json, sys
app = json.load(sys.stdin)
a = app.get("status") or {}
op = a.get("operationState") or {}
print(json.dumps({
    "conditions": [(c.get("type"), (c.get("message") or "")[:300]) for c in a.get("conditions", [])],
    "sync": (a.get("sync") or {}).get("status"),
    "operation_phase": op.get("phase"),
    "operation_message": (op.get("message") or "")[:400],
    "resources": [
        "%s/%s:%s: %s" % (r.get("kind"), r.get("name"), r.get("status"), (r.get("message") or "")[:160])
        for r in (op.get("syncResult") or {}).get("resources", [])
    ],
}))'
}

wait_app() {
  local name="$1" i state
  for i in $(seq 1 30); do
    state="$(app_state "${name}")"
    if python3 -c 'import json,sys; d=json.loads(sys.argv[1]); phase=d.get("operation_phase"); types={c[0] for c in d.get("conditions") or []}; raise SystemExit(0 if phase in ("Succeeded","Failed","Error") or "InvalidSpecError" in types else 1)' "${state}"; then
      echo "${state}"
      return
    fi
    sleep 2
  done
  echo "${state}"
}

record() {
  local name="$1" out="$2"
  python3 -c 'import json,sys; d=json.loads(sys.argv[2]); d["app"]=sys.argv[1]; d["revision"]=sys.argv[3]; print(json.dumps(d))' \
    "${name}" "$(wait_app "${name}")" "${REV}" | tee -a "${out}"
  row check clusterrole_exists value "$(k get clusterrole exp07-probe --ignore-not-found -o name)" | tee -a "${out}"
  row check configmap_exists value "$(k -n ledger-team-staging get configmap exp07-probe --ignore-not-found -o name)" | tee -a "${out}"
}

before() {
  local out="${RESULTS}/before.jsonl"
  cleanup_probe
  : > "${out}"
  k -n argocd get appproject default -o json | python3 -c '
import json,sys
spec=json.load(sys.stdin)["spec"]
print(json.dumps({"check":"default_project","sourceRepos":spec.get("sourceRepos"),"destinations":spec.get("destinations"),"clusterResourceWhitelist":spec.get("clusterResourceWhitelist")}))
' | tee -a "${out}"
  probe_app exp07-default-bypass default experiments/07-lock-default-project/probe/bypass
  record exp07-default-bypass "${out}"
  cleanup_probe
}

after() {
  local out="${RESULTS}/after.jsonl"
  cleanup_probe
  : > "${out}"
  probe_app exp07-default-bypass default experiments/07-lock-default-project/probe/bypass
  record exp07-default-bypass "${out}"
  cleanup_probe
}

platform() {
  local out="${RESULTS}/platform.jsonl"
  cleanup_probe
  : > "${out}"
  probe_app exp07-platform-configmap idp-platform experiments/07-lock-default-project/probe/configmap-only
  record exp07-platform-configmap "${out}"
  cleanup_probe
  probe_app exp07-platform-clusterrole idp-platform experiments/07-lock-default-project/probe/clusterrole-only
  record exp07-platform-clusterrole "${out}"
  cleanup_probe
}

heal() {
  local out="${RESULTS}/heal.jsonl" trial start now spec op
  local trials="${HEAL_TRIALS:-6}" gap="${HEAL_GAP_S:-30}"
  : > "${out}"
  for trial in $(seq 1 "${trials}"); do
    if [[ "${trial}" != 1 ]]; then
      sleep "${gap}"
    fi
    k -n argocd patch appproject default --type merge -p '{"spec":{"sourceRepos":["*"]}}' >/dev/null
    start=$(date +%s)
    k -n argocd annotate application idp-tenants argocd.argoproj.io/refresh=hard --overwrite >/dev/null
    for _ in $(seq 1 90); do
      spec="$(k -n argocd get appproject default -o json | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["spec"].get("sourceRepos")))')"
      if [[ "${spec}" == "[]" ]]; then
        break
      fi
      sleep 2
    done
    now=$(( $(date +%s) - start ))
    op="$(k -n argocd get application idp-tenants -o json | python3 -c '
import datetime, json, sys
start = int(sys.argv[1])
s = json.load(sys.stdin)["status"].get("operationState", {})
def rel(key):
    v = s.get(key)
    if not v:
        return "none"
    t = datetime.datetime.strptime(v, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
    return str(int(t.timestamp()) - start)
print(rel("startedAt"), rel("finishedAt"), s.get("operation", {}).get("initiatedBy", {}).get("automated", False))
' "${start}")"
    set -- ${op}
    row trial "${trial}" sourceRepos "${spec}" seconds "${now}" \
      sync_started_s "$1" sync_finished_s "$2" automated "$3" | tee -a "${out}"
    if [[ "${spec}" != "[]" ]]; then
      echo "self-heal did not restore the lock; re-applying rendered default project" >&2
      k apply -f "${SCRIPT_DIR}/../../rendered-tenants/_platform/default-project.yaml" >/dev/null
      exit 1
    fi
  done
}

case "${MODE}" in
  before) before ;;
  after) after ;;
  platform) platform ;;
  heal) heal ;;
  *) echo "Usage: $0 before|after|platform [revision] | heal" >&2; exit 1 ;;
esac
