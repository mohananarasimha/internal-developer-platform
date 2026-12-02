#!/usr/bin/env bash
# Experiment 08: what the payments Argo CD account can do before and after
# gitops/argocd/argocd-rbac-cm.yaml.
#
#   run-checks.sh before
#   run-checks.sh after
#
# The password for the local `payments` account is generated here and stored in
# argocd-secret. It is not printed and not written to results/.
# `before` removes policy.csv, measures, and the EXIT trap puts the git policy back.
set -euo pipefail

MODE="${1:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
RESULTS="${SCRIPT_DIR}/results"
RBAC_FILE="${REPO_ROOT}/gitops/argocd/argocd-rbac-cm.yaml"
CM_FILE="${REPO_ROOT}/gitops/argocd/argocd-cm.yaml"
ADDR="127.0.0.1:18081"
WORKDIR="/tmp/idp-exp08"
mkdir -p "${RESULTS}" "${WORKDIR}"
chmod 700 "${WORKDIR}"

k() { kubectl --context kind-idp-local "$@"; }
row() { python3 -c 'import json,sys; print(json.dumps(dict(zip(sys.argv[1::2], sys.argv[2::2]))))' "$@"; }

restore_policy() {
  k apply -f "${RBAC_FILE}" >/dev/null
}
trap restore_policy EXIT

ensure_api() {
  if ! curl -skf -o /dev/null "https://${ADDR}/healthz"; then
    k -n argocd port-forward svc/argocd-server 18081:443 >"${WORKDIR}/pf.log" 2>&1 &
    echo $! >"${WORKDIR}/pf.pid"
    local _
    for _ in $(seq 1 20); do
      curl -skf -o /dev/null "https://${ADDR}/healthz" && break
      sleep 1
    done
  fi
  curl -skf -o /dev/null "https://${ADDR}/healthz"
}

login() {
  local user="$1" pw="$2" cfg="$3"
  rm -f "${cfg}"
  argocd login "${ADDR}" --username "${user}" --password "${pw}" --insecure --grpc-web \
    --config "${cfg}" --name "exp08-${user}" >/dev/null
}

ensure_account() {
  k apply -f "${CM_FILE}" >/dev/null
  local admin_pw pay_pw
  admin_pw="$(k -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)"
  login admin "${admin_pw}" "${WORKDIR}/admin.cfg"
  pay_pw="$(python3 -c 'import secrets; print(secrets.token_urlsafe(18))')"
  argocd account update-password --account payments --current-password "${admin_pw}" \
    --new-password "${pay_pw}" --config "${WORKDIR}/admin.cfg" --grpc-web >/dev/null
  umask 077
  printf '%s' "${pay_pw}" >"${WORKDIR}/payments.pw"
  chmod 600 "${WORKDIR}/payments.pw"
  unset admin_pw pay_pw
  login payments "$(cat "${WORKDIR}/payments.pw")" "${WORKDIR}/payments.cfg"
}

can() {
  local action="$1" resource="$2" sub="$3" answer
  answer="$(argocd account can-i "${action}" "${resource}" "${sub}" \
    --config "${WORKDIR}/payments.cfg" --grpc-web 2>&1 | tr -d '\n' || true)"
  row check can-i action "${action}" resource "${resource}" sub "${sub}" allowed "${answer}"
}

call() {
  local name="$1"
  shift
  local out="${WORKDIR}/call.txt" code
  set +e
  "$@" --config "${WORKDIR}/payments.cfg" --grpc-web >"${out}" 2>&1
  code=$?
  set -e
  python3 -c '
import json, sys
text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
code = int(sys.argv[3])
msg = ""
low = text.lower()
if "permission denied" in low:
    msg = next(ln.strip() for ln in text.splitlines() if "permission denied" in ln.lower())[:240]
elif code == 0:
    project = next((ln.strip() for ln in text.splitlines() if ln.startswith("Project:")), "")
    msg = project or "ok"
else:
    msg = next((ln.strip()[:240] for ln in text.splitlines() if ln.strip()), "")
print(json.dumps({"check": sys.argv[2], "exit": code, "detail": msg}))
' "${out}" "${name}" "${code}"
}

k8s_door() {
  local ns verb answer
  while read -r ns verb; do
    answer="$(k --as=dev@payments.example --as-group=team:payments-team -n "${ns}" \
      auth can-i "${verb}" applications.argoproj.io 2>/dev/null || true)"
    row check kubectl-can-i namespace "${ns}" verb "${verb}" resource applications.argoproj.io allowed "${answer}"
  done <<'EOF'
argocd create
argocd get
payments-team-staging create
payments-team-staging get
EOF
}

wait_can() {
  local want="$1" got _ 
  for _ in $(seq 1 20); do
    got="$(argocd account can-i get applications 'team-payments-team/staging-payments-api' \
      --config "${WORKDIR}/payments.cfg" --grpc-web 2>/dev/null | tr -d '\n' || true)"
    [[ "${got}" == "${want}" ]] && return 0
    sleep 1
  done
  echo "can-i stayed '${got}', wanted '${want}'" >&2
  return 1
}

measure() {
  local out="$1"
  : >"${out}"
  can get applications 'team-payments-team/staging-payments-api' | tee -a "${out}"
  can get applications 'team-payments-team/prod-payments-api' | tee -a "${out}"
  can get applications 'team-ledger-team/staging-ledger-api' | tee -a "${out}"
  can get applications 'idp-platform/idp-tenants' | tee -a "${out}"
  can sync applications 'team-payments-team/staging-payments-api' | tee -a "${out}"
  can sync applications 'team-ledger-team/staging-ledger-api' | tee -a "${out}"
  can create applications 'team-payments-team/exp08-probe' | tee -a "${out}"
  can create applications 'idp-platform/exp08-probe' | tee -a "${out}"
  can update applications 'team-payments-team/staging-payments-api' | tee -a "${out}"
  can delete applications 'idp-platform/idp-tenants' | tee -a "${out}"
  can get projects 'team-payments-team' | tee -a "${out}"
  can get projects 'team-ledger-team' | tee -a "${out}"
  call app-get-payments argocd app get staging-payments-api | tee -a "${out}"
  call app-get-ledger argocd app get staging-ledger-api | tee -a "${out}"
  call app-sync-payments argocd app sync staging-payments-api --timeout 90 | tee -a "${out}"
  call app-create-platform argocd app create exp08-probe \
    --project idp-platform \
    --repo https://github.com/mohananarasimha/internal-developer-platform.git \
    --path experiments/07-lock-default-project/probe/configmap-only \
    --dest-server https://kubernetes.default.svc \
    --dest-namespace ledger-team-staging \
    --revision main | tee -a "${out}"
  row check probe-application-exists \
    value "$(k -n argocd get application exp08-probe --ignore-not-found -o name)" | tee -a "${out}"
  if k -n argocd get application exp08-probe --ignore-not-found -o name | grep -q .; then
    k -n argocd delete application exp08-probe --wait=false >/dev/null
    echo "exp08-probe was created; deleted and failing" >&2
    exit 1
  fi
  k8s_door | tee -a "${out}"
}

before() {
  k apply -f "${CM_FILE}" >/dev/null
  if k -n argocd get cm argocd-rbac-cm -o json | python3 -c 'import json,sys; d=json.load(sys.stdin).get("data") or {}; raise SystemExit(0 if "policy.csv" in d else 1)'; then
    k -n argocd patch cm argocd-rbac-cm --type json -p '[{"op":"remove","path":"/data/policy.csv"}]' >/dev/null
  fi
  ensure_account
  wait_can no
  measure "${RESULTS}/before.jsonl"
}

after() {
  k apply -f "${RBAC_FILE}" >/dev/null
  ensure_account
  wait_can yes
  measure "${RESULTS}/after.jsonl"
}

ensure_api
case "${MODE}" in
  before) before ;;
  after) after ;;
  *) echo "Usage: $0 before|after" >&2; exit 1 ;;
esac
