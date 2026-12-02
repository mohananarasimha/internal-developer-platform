# Experiment 08: Argo CD API Access Before and After a Team Role

## QUESTION

Experiments 06 and 07 showed what an Application is allowed to deploy once it exists. They created those Applications as cluster admin. The payments developer was never checked against the Argo CD API.

With a local Argo CD account for payments and no extra policy, what can that account do? After `argocd-rbac-cm` grants get and sync only inside `team-payments-team`, what changes? And does that ConfigMap change what the same person can do with kubectl?

## HYPOTHESIS

- A logged-in account with no matching role is denied every call, including get and sync of its own Applications.
- The role lets `payments` get and sync `team-payments-team/*`, and get that project, because `argocd app get` also asks for `projects, get`. It does not let the account get ledger's Applications, get `idp-tenants`, or create an Application in `idp-platform`.
- The Kubernetes API is a different door. The payments developer, impersonated with the team group, still cannot create or get Applications, in `argocd` or in its own namespace, with or without the ConfigMap.

## SETUP

- **Cluster:** `kind` `idp-local`, Argo CD server image `quay.io/argoproj/argocd:v2.14.2`. The CLI used for the calls was `argocd` v3.3.6, with `--grpc-web`, against a port-forward to `argocd-server`.
- **Account:** `accounts.payments: apiKey, login` in [`argocd-cm.yaml`](../../gitops/argocd/argocd-cm.yaml). The password is set at run time with `argocd account update-password` and stored in `argocd-secret`. It is not in git and not in `results/`.
- **Policy under test:** [`argocd-rbac-cm.yaml`](../../gitops/argocd/argocd-rbac-cm.yaml). `policy.default` is unset, so an account with no role is denied. The built-in admin role is unchanged. `payments` is bound to `role:payments-team`, which allows `applications, get` and `applications, sync` on `team-payments-team/*`, and `projects, get` on `team-payments-team` only.
- **Kubernetes actor:** `dev@payments.example` in group `team:payments-team`, the same impersonation as Experiments 05 and 06. This is not the Argo CD account. Nothing in this lab maps that group through OIDC.
- [`run-checks.sh`](run-checks.sh) `before` removes `policy.csv`, measures, and an EXIT trap puts the git policy back. `after` applies the git ConfigMap and measures again.

```bash
./experiments/08-argocd-rbac/run-checks.sh before
./experiments/08-argocd-rbac/run-checks.sh after
```

## VARIABLE

`argocd-rbac-cm` `policy.csv`: absent, versus the payments role above. The account, the Applications, and the Kubernetes identity are the same in both runs.

## METRIC

- `argocd account can-i` answer (`yes` / `no`) for each action.
- Exit code of a real `app get`, `app sync`, and `app create`. `app create` targets project `idp-platform` and path `experiments/07-lock-default-project/probe/configmap-only`. The script fails if that Application exists afterwards.
- `kubectl auth can-i` for `applications.argoproj.io` as the payments developer.

## RESULT

12 `can-i` checks and 4 real calls in each run. Raw rows: [`results/before.jsonl`](results/before.jsonl), [`results/after.jsonl`](results/after.jsonl).

| Call as `payments` | no policy | payments role |
|---|---|---|
| can-i get `team-payments-team/staging-payments-api` and `prod-payments-api` | no | **yes** |
| can-i sync `team-payments-team/staging-payments-api` | no | **yes** |
| can-i get project `team-payments-team` | no | **yes** |
| can-i get or sync `team-ledger-team/staging-ledger-api` | no | no |
| can-i get `idp-platform/idp-tenants` | no | no |
| can-i get project `team-ledger-team` | no | no |
| can-i create in `team-payments-team` or in `idp-platform` | no | no |
| can-i update its own Application | no | no |
| can-i delete `idp-platform/idp-tenants` | no | no |
| `argocd app get staging-payments-api` | exit 20, `PermissionDenied` | exit 0, `Project: team-payments-team` |
| `argocd app get staging-ledger-api` | exit 20, `PermissionDenied` | exit 20, `PermissionDenied` |
| `argocd app sync staging-payments-api` | exit 20, `PermissionDenied` | exit 0, `Project: team-payments-team` |
| `argocd app create exp08-probe` in `idp-platform` | exit 20, `permission denied: applications, create, idp-platform/exp08-probe` | same denial |

`exp08-probe` did not exist after either create attempt. All five Applications were `Synced/Healthy` after both runs.

`kubectl auth can-i` as the payments developer was `no` for create and get of `applications.argoproj.io`, in `argocd` and in `payments-team-staging`, in both runs.

The first live attempt, before `projects, get` was in the role, is not in `results/`. `can-i get applications` was already `yes`, and `argocd app get` still returned `permission denied: projects, get, team-payments-team`. That is why the role includes `projects, get`. The recorded `after` run is the role with that line.

## INTERPRETATION

- An account with no role is not a viewer. Every recorded call was denied, including get of the account's own Applications.
- The role opens exactly the two operations a team needs on Applications the platform already created: look at them, and sync them. Creating an Application in `idp-platform`, or in the team's own project, stays denied. So the account cannot point a new Application at the privileged project.
- `app get` is not only an applications permission. Argo CD also checks `projects, get` for the Application's project. Granting that for `team-payments-team` did not grant it for `team-ledger-team`.
- The ConfigMap does not move the Kubernetes result. The payments developer could not create Application objects before or after. This policy is enforced by `argocd-server` on the Argo CD API.

## LESSON

Project whitelists and API RBAC close different doors. The project decides what an Application may deploy. The RBAC role decides which account may create or sync one. A team account that can only get and sync inside its own project cannot use `idp-platform` as a bypass. kubectl is not that door: this ConfigMap does not apply to it.

## LIMITATIONS

- The Argo CD account and the Kubernetes group are not the same identity. There is no OIDC on this cluster, so the group `team:payments-team` is not a subject in `policy.csv`. The binding is the local account name `payments`.
- `policy.csv` is not consulted when a cluster admin creates an Application with kubectl. Experiment 07 measured that path while `default` was still open. This experiment did not repeat a cluster-admin create.
- The sync check is the CLI exit code. Exit 0 means the server accepted the sync. The captured detail is the `Project:` line from the CLI output, not a separate phase field.
- One account, one team, one cluster. Ledger does not have a local account in this run. Admin was used only to set the password and was not included in the matrix.
- The password is rotated by the script on every run and kept in the cluster secret. It was not recorded.
