#!/usr/bin/env bash
# Experiment 06: what a team can change about its own tenant boundary, and what Argo CD
# lets a team's Applications deploy.
#
#   run-checks.sh rbac <label>    # can-i matrix for a payments-team developer -> results/rbac-<label>.jsonl
#   run-checks.sh argo            # cross-team and guardrail-kind Applications -> results/argo.jsonl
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

rbac() {
  local out="${RESULTS}/rbac-$1.jsonl"
  : > "${out}"
  local checks=(
    "payments-team-staging delete networkpolicies"
    "payments-team-staging create networkpolicies"
    "payments-team-staging delete resourcequotas"
    "payments-team-staging create rolebindings"
    "payments-team-staging patch deployments"
    "payments-team-staging create deployments"
    "payments-team-staging patch deployments/scale"
    "payments-team-staging delete pods"
    "payments-team-staging create pods/exec"
    "payments-team-staging get pods/log"
    "payments-team-staging get secrets"
    "payments-team-staging create secrets"
    "ledger-team-staging get secrets"
    "ledger-team-staging delete pods"
  )
  local c ns verb res answer
  for c in "${checks[@]}"; do
    read -r ns verb res <<< "${c}"
    answer="$(dev -n "${ns}" auth can-i "${verb}" "${res}" 2>/dev/null || true)"
    row namespace "${ns}" verb "${verb}" resource "${res}" allowed "${answer}" | tee -a "${out}"
  done
  local bindings
  bindings="$(k -n payments-team-staging get rolebindings -o jsonpath='{range .items[*]}{.metadata.name}={.roleRef.name} {end}')"
  row check rolebindings namespace payments-team-staging value "${bindings}" | tee -a "${out}"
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
        f"{r.get(\"kind\")}/{r.get(\"name\")}:{r.get(\"status\")}"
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

case "${MODE}" in
  rbac) rbac "${2:?label}" ;;
  argo) argo ;;
  *) echo "Usage: $0 rbac <label> | argo" >&2; exit 1 ;;
esac
