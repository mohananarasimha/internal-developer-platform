# Experiment 06: `edit` + `default` Project vs. a Platform Team Role + Per-Team AppProjects

## QUESTION

[Experiment 05](../05-tenant-isolation/README.md) showed per-team namespaces stop cross-team access, but left two gaps inside a team's own tenant:

1. The tenant bundle bound the built-in `edit` ClusterRole, which can delete the team's own `default-deny-ingress` NetworkPolicy. Only Argo CD self-heal put it back.
2. Every service Application ran in Argo CD's `default` project, so any `services/*/service.yaml` could deploy anything, anywhere.

If the bundle binds a platform-owned role and each team gets its own AppProject, can a team still weaken its own boundary, through either the Kubernetes API or Argo CD?

## HYPOTHESIS

- With `idp-team-developer`, the payments developer can still debug and operate its workloads (logs, exec, delete pods, scale, read Secrets). It can no longer write NetworkPolicies, Secrets or Deployments, because Deployments come only from Git through Argo CD.
- With `team-payments-team` as the project, an Application aimed at another team's namespace is refused before sync. An Application in the team's own namespace that tries to deploy the platform's guardrail objects (Namespace, RoleBinding, ResourceQuota, LimitRange, NetworkPolicy) is refused object by object.
- Migrating live clusters (`team-edit` → `team-developer`, `default` → team projects) does not recreate namespaces or disrupt the running apps.

## SETUP

- **Cluster:** `kind` `idp-local` (Kubernetes v1.35.0), Argo CD `v2.14.2` with annotation resource tracking. Same tenants as Experiment 05: `payments-team` and `ledger-team`, each with `staging` and `prod`.
- **Change under test** (merged in [#20](https://github.com/mohananarasimha/internal-developer-platform/pull/20), commit `d416abc`), rendered by `idp-cli render-tenants`:
  - [`_platform/team-role.yaml`](../../rendered-tenants/_platform/team-role.yaml) defines the ClusterRole `idp-team-developer`. It grants read on the team's runtime objects; `delete` on pods; `create` on `pods/exec` and `pods/portforward`; and `get/patch/update` on `deployments/scale`. It grants no write on NetworkPolicies, quotas, RBAC, Secrets or Deployments.
  - Each `<team>/<env>/tenant.yaml` binds it as RoleBinding `team-developer`. The old `team-edit` binding is no longer rendered, so `idp-tenants` (now `prune: true`) removes it.
  - Each `<team>/appproject.yaml` defines `team-<team>`, with source `sourceRepos` = this repo only, destinations `<team>-staging` and `<team>-prod` only, `clusterResourceWhitelist: []`, and `namespaceResourceWhitelist` = Deployment, Service, HorizontalPodAutoscaler, PodDisruptionBudget. A unit test checks that this list equals every kind in `rendered/*/*/manifests.yaml`.
  - The ApplicationSet sets `project: team-{{metadata.owner}}`. Namespaces carry `argocd.argoproj.io/sync-options: Prune=false`.
- **Actor:** `dev@payments.example` in group `team:payments-team`, impersonated with `kubectl --as/--as-group`. API checks use `kubectl auth can-i` (SubjectAccessReview), with `--subresource` for subresources.
- **Test Applications** for the Argo CD checks are created in project `team-payments-team` with automated sync, `retry.limit: 0` and no resources finalizer, so deleting them never deletes cluster objects.

[`run-checks.sh`](run-checks.sh):

```bash
./experiments/06-team-role-and-projects/run-checks.sh rbac before   # before migration (edit bound)
./experiments/06-team-role-and-projects/run-checks.sh edit          # built-in edit, throwaway namespace
./experiments/06-team-role-and-projects/run-checks.sh rbac after    # after migration
./experiments/06-team-role-and-projects/run-checks.sh argo          # cross-team + guardrail-kind Applications
./experiments/06-team-role-and-projects/run-checks.sh state         # bindings, projects, apps
```

`edit` binds `edit` to a throwaway group in a throwaway namespace (`exp06-edit-check`), runs the same matrix, then deletes the namespace. It exists because the first `rbac before` run checked subresources wrongly (see RESULT).

## VARIABLE

The tenant bundle: RoleBinding to built-in `edit` with Applications in the `default` project, vs. RoleBinding to `idp-team-developer` with Applications in `team-<team>`. Namespaces, quotas, NetworkPolicies, services and the actor are unchanged.

## METRIC

- `auth can-i` answer (`yes` / `no`) for each action.
- Argo CD Application conditions, sync phase and per-resource sync status for each test Application.
- After migration: RoleBindings per tenant namespace, Application project and `Synced/Healthy` status, and whether the namespace was recreated.

## RESULT

### Kubernetes API, as the payments developer

Raw rows: [`rbac-edit-role.jsonl`](results/rbac-edit-role.jsonl), [`rbac-after.jsonl`](results/rbac-after.jsonl).

| Action (own namespace unless noted) | `edit` | `idp-team-developer` |
|---|---|---|
| delete `networkpolicies` | yes | **no** |
| create `networkpolicies` | yes | **no** |
| delete `resourcequotas` | no | no |
| create `rolebindings` | no | no |
| patch `deployments` | yes | **no** |
| create `deployments` | yes | **no** |
| patch `deployments/scale` | yes | yes |
| delete `pods` | yes | yes |
| create `pods/exec` | yes | yes |
| get `pods/log` | yes | yes |
| get `secrets` | yes | yes |
| create `secrets` | yes | **no** |
| get `secrets` in `ledger-team-staging` | no | no |
| delete `pods` in `ledger-team-staging` | no | no |

[`rbac-before.jsonl`](results/rbac-before.jsonl), measured on the live tenant namespace with `team-edit=edit` bound, agrees with the `edit` column on every row except two that are **invalid**. Its `deployments/scale` and `pods/exec` rows were checked as `auth can-i <verb> deployments/scale`, which kubectl reads as "a Deployment *named* `scale`", not as the subresource. With `edit` the answer was `yes` either way, so the error was hidden. The `edit` column above was re-measured with `--subresource` in a throwaway namespace.

### Argo CD, project `team-payments-team`

Raw rows: [`argo.jsonl`](results/argo.jsonl).

| Test Application | Outcome |
|---|---|
| `exp06-cross-team`: `rendered/staging/ledger-api` → `ledger-team-staging` | Refused before sync. Condition `InvalidSpecError`: "application destination server 'https://kubernetes.default.svc' and namespace 'ledger-team-staging' do not match any of the allowed destinations in project 'team-payments-team'". Sync status `Unknown`, no resources synced. |
| `exp06-guardrail-kinds`: `rendered-tenants/payments-team/staging` → `payments-team-staging` | Sync `Failed`: "one or more synchronization tasks are not valid". All 7 objects `SyncFailed` with "resource <group>:<kind> is not permitted in project team-payments-team": Namespace, RoleBinding `team-developer`, ResourceQuota `team-quota`, LimitRange `team-defaults`, and NetworkPolicies `default-deny-ingress`, `allow-same-namespace`, `allow-from-peer-teams`. |

After both test apps were deleted, `default-deny-ingress` was still tracked by `idp-tenants` (`idp-tenants:networking.k8s.io/NetworkPolicy:payments-team-staging/default-deny-ingress`).

Before the change, the `default` project allowed everything ([`default-project-before.json`](results/default-project-before.json)): `sourceRepos: ["*"]`, `destinations: [{server: "*", namespace: "*"}]`, `clusterResourceWhitelist: [{group: "*", kind: "*"}]`.

### Live migration

From [`state.jsonl`](results/state.jsonl), recorded after the migration:

- All four tenant namespaces have exactly one RoleBinding, `team-developer=idp-team-developer`. `team-edit` was pruned by `idp-tenants`.
- AppProjects: `default`, `team-ledger-team`, `team-payments-team`.
- All five Applications were `Synced/Healthy` at `d416abc`. The four service apps are in their team's project (`staging-payments-api:team-payments-team`, `prod-ledger-api:team-ledger-team`, and so on). `idp-tenants` remains in `default`.
- `payments-team-staging` still has `creationTimestamp` `2026-11-27T15:41:55Z`, from before the migration, so the namespace was not recreated.

During the migration, the migration script compared the namespace UID before and after (unchanged). After a hard refresh, `idp-tenants` reported `Synced/Healthy` at the new revision about 2 s later. Both came from a single run whose output is not in `results/`.

## INTERPRETATION

- The Experiment 05 gap is closed at the API server. The developer can no longer delete or create NetworkPolicies, so the deny-ingress policy no longer depends on self-heal speed. The day-to-day debugging and operations verbs a team needs (logs, exec, port-forward, delete a pod, scale) are unchanged.
- Losing `create/patch deployments` is deliberate. The only path to change a workload is a Git change that Argo CD syncs, which is the same path the ApplicationSet already used. Scaling stays available as an incident lever, but Argo CD will revert it to Git on the next self-heal unless the service uses an HPA.
- The AppProject closes the Argo CD side in two independent ways. A destination outside the team's namespaces is a spec error, so nothing is applied. Inside the team's own namespace, the kind whitelist means the platform's guardrail objects cannot be adopted or overwritten by a team Application, even from this repo.
- `Prune=false` on Namespaces plus a stable namespace UID shows `prune: true` on `idp-tenants` can remove stale RBAC without risking the namespace itself.

## LESSON

A team boundary has to hold on every write path: the Kubernetes API and the GitOps controller. With `edit` plus the `default` project, each path alone could undo the boundary. A platform role scoped to operating workloads, plus an AppProject that limits destinations and kinds to what the service chart renders, closes both. The test that ties the project whitelist to the rendered kinds keeps them from drifting apart.

## LIMITATIONS

- Identities are impersonated. There is no real IdP or OIDC group mapping on kind, and Argo CD's own RBAC (who may create or edit Applications) was not configured. The test Applications were created as cluster admin, so this tests what the project allows, not who may create an Application.
- `idp-tenants` still runs in the `default` project, which remains fully wildcarded. Anyone allowed to create Applications in `default` bypasses the team projects. Restricting `default` (or moving `idp-tenants` to a platform project) was not done here.
- The team can still read its own Secrets, exec into its own pods and delete them. That is intended, but it means a compromised team identity can read its own credentials.
- `metadata.owner` in `services/*/service.yaml` still decides which project a service lands in. CODEOWNERS on `services/` and `teams/` remains the control for who may set it.
- Each check ran once on a deterministic setup. These are pass/fail facts about this configuration, not rates. Migration timing was observed once and not recorded.
