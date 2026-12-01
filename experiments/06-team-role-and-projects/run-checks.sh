#!/usr/bin/env bash
# Experiment 06: what a team can change about its own tenant boundary, and what Argo CD
# lets a team's Applications deploy.
#
#   run-checks.sh rbac <label>    # can-i matrix for a payments-team developer -> results/rbac-<label>.jsonl
#   run-checks.sh edit            # same matrix for the built-in edit role, in a throwaway namespace
#   run-checks.sh argo            # cross-team and guardrail-kind Applications -> results/argo.jsonl
#   run-checks.sh state           # RoleBindings, AppProjects and Applications -> results/state.jsonl
#
# Subresources are checked with --subresource: `auth can-i create pods/exec` would ask about
# a pod *named* exec, not the exec subresource.
#
# Identity is impersonated (--as/--as-group). Test Applications have no resources finalizer,
# so deleting them never deletes cluster objects.
set -euo pipefail

MODE="${1:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESULTS="${SCRIPT_DIR}/results"
mkdir -p "${RESULTS}"
REPO_URL="https://github.com/mohananarasimha/internal-developer-platform.git"
k() { kubectl --context kind-idp-local "$@"; }
dev() { k --as=dev@payments.example --as-group=team:payments-team "$@"; }

row() { python3 -c 'import json,sys; print(json.dumps(dict(zip(sys.argv[1::2], sys.argv[2::2]))))' "$@"; }

# "<verb> <resource> [subresource]"; checked in OWN_NS unless prefixed with "other:".
CHECKS=(
  "delete networkpolicies"
  "create networkpolicies"
  "delete resourcequotas"
  "create rolebindings"
  "patch deployments"
  "create deployments"
  "patch deployments scale"
  "delete pods"
  "create pods exec"
  "get pods log"
  "get secrets"
  "create secrets"
  "other:get secrets"
  "other:delete pods"
)

matrix() {
  local out="$1" own="$2" other="$3"
  shift 3
  local c ns verb res sub answer
  for c in "${CHECKS[@]}"; do
    ns="${own}"
    if [[ "${c}" == other:* ]]; then ns="${other}"; c="${c#other:}"; fi
    read -r verb res sub <<< "${c}"
    answer="$(k "$@" -n "${ns}" auth can-i "${verb}" "${res}" ${sub:+--subresource="${sub}"} 2>/dev/null || true)"
    row namespace "${ns}" verb "${verb}" resource "${res}${sub:+/${sub}}" allowed "${answer}" | tee -a "${out}"
  done
}

rbac() {
  local out="${RESULTS}/rbac-$1.jsonl"
  : > "${out}"
  matrix "${out}" payments-team-staging ledger-team-staging \
    --as=dev@payments.example --as-group=team:payments-team
  local bindings
  bindings="$(k -n payments-team-staging get rolebindings -o jsonpath='{range .items[*]}{.metadata.name}={.roleRef.name} {end}')"
  row check rolebindings namespace payments-team-staging value "${bindings}" | tee -a "${out}"
}

edit() {
  local out="${RESULTS}/rbac-edit-role.jsonl" ns=exp06-edit-check
  : > "${out}"
  k create namespace "${ns}" >/dev/null
  k -n "${ns}" create rolebinding edit-check --clusterrole=edit --group=team:exp06-edit >/dev/null
  matrix "${out}" "${ns}" ledger-team-staging --as=dev@exp06.example --as-group=team:exp06-edit
  k delete namespace "${ns}" --wait=false >/dev/null
}

test_app() {
  local name="$1" path="$2" dest="$3"
  k apply -f - >/dev/null <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: ${name}
  namespace: argocd
spec:
  project: team-payments-team
  source:
    repoURL: ${REPO_URL}
    targetRevision: main
    path: ${path}
  destination:
    server: https://kubernetes.default.svc
    namespace: ${dest}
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
a = json.load(sys.stdin)["status"]
op = (a.get("operationState") or {})
print(json.dumps({
    "conditions": [(c["type"], c["message"][:300]) for c in a.get("conditions", [])],
    "sync": (a.get("sync") or {}).get("status"),
    "operation_phase": op.get("phase"),
    "operation_message": (op.get("message") or "")[:400],
    "synced_resources": [
        "%s/%s:%s: %s" % (r.get("kind"), r.get("name"), r.get("status"), r.get("message", "")[:160])
        for r in (op.get("syncResult") or {}).get("resources", [])
    ],
}))'
}

argo() {
  local out="${RESULTS}/argo.jsonl"
  : > "${out}"
  # payments-team project, ledger-team destination: must be refused before any sync.
  test_app exp06-cross-team rendered/staging/ledger-api ledger-team-staging
  # payments-team project and namespace, but the platform's own guardrail objects.
  test_app exp06-guardrail-kinds rendered-tenants/payments-team/staging payments-team-staging
  sleep 20
  local name
  for name in exp06-cross-team exp06-guardrail-kinds; do
    python3 -c 'import json,sys; d=json.loads(sys.argv[2]); d["app"]=sys.argv[1]; print(json.dumps(d))' \
      "${name}" "$(app_state "${name}")" | tee -a "${out}"
  done
  k -n argocd delete application exp06-cross-team exp06-guardrail-kinds --wait=true >/dev/null
  # Nothing the guardrail app pointed at may have changed hands.
  row check tenant_objects_still_tracked_by \
    value "$(k -n payments-team-staging get networkpolicy default-deny-ingress -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/tracking-id}')" \
    | tee -a "${out}"
}

state() {
  local out="${RESULTS}/state.jsonl" ns
  : > "${out}"
  for ns in payments-team-staging payments-team-prod ledger-team-staging ledger-team-prod; do
    row check rolebindings namespace "${ns}" \
      value "$(k -n "${ns}" get rolebindings -o jsonpath='{range .items[*]}{.metadata.name}={.roleRef.name} {end}')" \
      | tee -a "${out}"
  done
  row check appprojects value "$(k -n argocd get appprojects -o jsonpath='{range .items[*]}{.metadata.name} {end}')" \
    | tee -a "${out}"
  row check applications \
    value "$(k -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name}:{.spec.project}:{.status.sync.status}/{.status.health.status}:{.status.sync.revision} {end}')" \
    | tee -a "${out}"
}

case "${MODE}" in
  rbac) rbac "${2:?label}" ;;
  edit) edit ;;
  argo) argo ;;
  state) state ;;
  *) echo "Usage: $0 rbac <label> | edit | argo | state" >&2; exit 1 ;;
esac
