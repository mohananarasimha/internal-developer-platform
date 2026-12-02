"""The payments Argo CD role is get/sync on its own project, nothing else."""

from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parents[3]


def test_payments_argocd_role_is_get_and_sync_only() -> None:
    rbac = yaml.safe_load(
        (REPO_ROOT / "gitops/argocd/argocd-rbac-cm.yaml").read_text(encoding="utf-8")
    )
    lines = [line.strip() for line in rbac["data"]["policy.csv"].splitlines() if line.strip()]
    assert lines == [
        "p, role:payments-team, applications, get, team-payments-team/*, allow",
        "p, role:payments-team, applications, sync, team-payments-team/*, allow",
        "p, role:payments-team, projects, get, team-payments-team, allow",
        "g, payments, role:payments-team",
    ]


def test_argocd_cm_keeps_tracking_method_and_declares_payments_account() -> None:
    cm = yaml.safe_load((REPO_ROOT / "gitops/argocd/argocd-cm.yaml").read_text(encoding="utf-8"))
    assert cm["data"]["application.resourceTrackingMethod"] == "annotation"
    assert cm["data"]["accounts.payments"] == "apiKey, login"
