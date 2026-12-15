# Experiment 07: Wildcard `default` Project vs. a Locked Default and `idp-platform`

## QUESTION

[Experiment 06](../06-team-role-and-projects/README.md) put each team's service Applications in a project that can only deploy the chart's kinds into that team's namespaces. `idp-tenants`, the Application that owns those boundaries, stayed in Argo CD's `default` project. That project allows every repo, every namespace and every kind.

Can an Application left in `default` still create a cluster-scoped object and write into another team's namespace? Does moving `idp-tenants` into a platform project and replacing the `default` spec close that, without recreating namespaces or unsyncing the service apps?

## HYPOTHESIS

- While `default` is the install-time wildcard, an Application in `default` can create a ClusterRole and a ConfigMap in `ledger-team-staging`.
- After `default` is replaced by the rendered lock (no repos, no destinations, no cluster kinds, and a namespaced whitelist of a kind nothing renders), the same Application is refused before sync and creates nothing.
- `idp-platform` refuses a ConfigMap, because that kind is not in the tenant bundle. It still allows a ClusterRole, because the tenant bundle contains one and the project whitelist is by kind, not by name.
- `idp-tenants` can run in `idp-platform` and self-heal a hand-edit of `default`. An empty destination namespace on the Application does not match the project and must be set.

## SETUP

- **Cluster:** `kind` `idp-local` (Kubernetes v1.35.0), Argo CD `v2.14.2`, annotation tracking. Same tenants as Experiment 06.
- **Change under test:** `idp render-tenants` now also writes:
  - [`_platform/platform-project.yaml`](../../rendered-tenants/_platform/platform-project.yaml), AppProject `idp-platform`. Source repo is this repo only. Destinations are the four `<team>-<env>` namespaces plus `argocd`. Cluster kinds are Namespace and ClusterRole. Namespaced kinds are LimitRange, ResourceQuota, AppProject, NetworkPolicy and RoleBinding. A unit test checks that this set equals the kinds in `rendered-tenants/`.
  - [`_platform/default-project.yaml`](../../rendered-tenants/_platform/default-project.yaml), which replaces `default`. `sourceRepos` and `destinations` are empty. `clusterResourceWhitelist` is empty, which denies cluster kinds. `namespaceResourceWhitelist` is the single kind `locked.idp.local/Nothing`. An empty namespaced whitelist would allow every namespaced kind, so the lock names a kind nothing renders.
- **Application spec:** [`tenants-application.yaml`](../../gitops/argocd/tenants-application.yaml) sets `project: idp-platform` and `destination.namespace: argocd`. Tenant objects still carry their own namespace. Cluster-scoped objects have none.
- **Probes:** [`probe/`](probe/) holds an empty-rules ClusterRole `exp07-probe` (it grants nothing) and a ConfigMap `exp07-probe` in `ledger-team-staging`. [`run-checks.sh`](run-checks.sh) creates an Application with `retry.limit: 0` and `finalizers: []`, waits until the sync Succeeds, Fails, or the spec is invalid, records the objects, then deletes the Application and both objects.

```bash
./experiments/07-lock-default-project/run-checks.sh before  exp07-lock-default-project
# then apply the platform project, point idp-tenants at it, and let it sync this change
./experiments/07-lock-default-project/run-checks.sh after    exp07-lock-default-project
./experiments/07-lock-default-project/run-checks.sh platform exp07-lock-default-project
./experiments/07-lock-default-project/run-checks.sh heal
```

The revision argument is the git ref Argo CD reads. These runs used the branch `exp07-lock-default-project` at `30c7599`, because `main` did not yet contain the probe manifests or the locked project.

## VARIABLE

Where platform Applications are allowed to land: Argo CD's wildcard `default` project, versus `default` locked and `idp-tenants` running in `idp-platform`. The probe manifests, the tenant namespaces and the service Applications are unchanged.

## METRIC

- Whether the probe Application syncs, and the Argo CD condition or per-resource message.
- Whether ClusterRole `exp07-probe` and ConfigMap `exp07-probe` exist after the sync attempt.
- Whether `payments-team-staging` keeps its UID, and whether the five Applications stay `Synced/Healthy`.
- Seconds from a hard refresh until `default.spec.sourceRepos` is `[]` again, after it was patched to `["*"]`, and when `idp-tenants`' last sync operation started and finished relative to that refresh.

## RESULT

Raw rows are in [`results/`](results/).

### `default`, before the lock

[`before.jsonl`](results/before.jsonl). The live project was the install default: `sourceRepos: ["*"]`, `destinations: [{server: "*", namespace: "*"}]`, `clusterResourceWhitelist: [{group: "*", kind: "*"}]`.

Application `exp07-default-bypass` (project `default`, path `probe/bypass`) reached `Synced` / operation `Succeeded` ("successfully synced (all tasks run)"). Argo CD reported `configmap/exp07-probe created` and the ClusterRole configured. Both objects existed. The script then deleted them.

### `default`, after the lock

[`after.jsonl`](results/after.jsonl). The same Application was not synced. Two `InvalidSpecError` conditions:

- "application destination server 'https://kubernetes.default.svc' and namespace 'ledger-team-staging' do not match any of the allowed destinations in project 'default'"
- "application repo https://github.com/mohananarasimha/internal-developer-platform.git is not permitted in project 'default'"

Sync status stayed `Unknown`. Neither object was created.

### What `idp-platform` itself still allows

[`platform.jsonl`](results/platform.jsonl).

| Probe Application | Outcome |
|---|---|
| `exp07-platform-configmap`, ConfigMap only | Sync `Failed`: "resource :ConfigMap is not permitted in project idp-platform". The ConfigMap was not created. |
| `exp07-platform-clusterrole`, ClusterRole only | Sync `Succeeded`. ClusterRole `exp07-probe` was created. The script deleted it. |

The platform project is not a name allow-list. Any Application placed in `idp-platform` can create any ClusterRole from this repo, and can write NetworkPolicies, RoleBindings, quotas and AppProjects into the tenant namespaces and `argocd`.

### Moving `idp-tenants`

[`state.json`](results/state.json), taken after the move and before this README commit.

The first attempt set `spec.project: idp-platform` but left `destination.namespace` empty. Argo CD reported `InvalidSpecError`: "application destination server 'https://kubernetes.default.svc' and namespace '' do not match any of the allowed destinations in project 'idp-platform'". The Application stayed `Unknown` for the whole 126 s poll and did not change `default`.

After `destination.namespace` was set to `argocd` and the Application was hard-refreshed onto `30c7599`, it was `Synced/Healthy` on the next poll, 4 s later. That is one observation. `payments-team-staging` kept UID `9331883c-c803-4277-8d31-2e169fe12338` and `creationTimestamp` `2026-11-27T15:41:55Z`. All four service Applications stayed `Synced/Healthy` in their team projects. `default.spec.sourceRepos` was `[]`.

### Self-heal of the lock

The first measurement (two trials, merged in #22) restored the lock after 2 s and 54 s, and did not explain the gap. It was repeated on Dec 15 with six trials, 30 s apart, recording `idp-tenants`' `operationState` after each one.

[`heal.jsonl`](results/heal.jsonl). Each trial patched `default.spec.sourceRepos` to `["*"]`, set a hard refresh on `idp-tenants`, and polled every 2 s (up to 180 s). Argo CD `v2.14.2`, no self-heal or reconciliation settings changed from the install.

| Trial | Lock restored after | Sync started after the refresh | Started by |
| --- | --- | --- | --- |
| 1 | 3 s | 1 s | automated |
| 2 | 132 s | 130 s | automated |
| 3 | 131 s | 130 s | automated |
| 4 | 132 s | 130 s | automated |
| 5 | 130 s | 130 s | automated |
| 6 | 133 s | 132 s | automated |

Every trial was repaired by `idp-tenants`' automated self-heal, and every trial ended with `sourceRepos: []`, the rendered whitelist (`locked.idp.local/Nothing`) and `idp-tenants` `Synced/Healthy`. The lock was never restored by anything other than that sync.

The hard refresh was seen immediately each time. The controller log ([`heal-controller.log`](results/heal-controller.log), filtered to `idp-tenants`) shows why trials 2–6 waited. On each of those refreshes it logged `Skipping auto-sync: already attempted sync to d434f06… with timeout 0s (retrying in 2m9.5s)`. The automated syncs themselves were exactly **162 s** apart, five times in a row (07:57:25, 08:00:07, 08:02:49, 08:05:31, 08:08:13, 08:10:55 UTC). Each trial started about 32 s after the previous sync (30 s gap plus the poll), so it waited the remaining ~130 s.

The delay is Argo CD refusing to self-heal to the same revision again too soon after its last attempt, not the detection. 162 s is `2 × 3⁴`, which fits Argo CD's self-heal backoff defaults (2 s base, factor 3, 300 s cap). The earlier 54 s result is `2 × 3³`. This run does not show why the wait stayed at 162 s instead of growing to the cap.

## INTERPRETATION

- The per-team projects do not matter for an Application that is allowed to use `default`. On this cluster that Application created a ClusterRole and wrote a ConfigMap into another team's namespace in one sync.
- Locking `default` closes that path at spec validation, before any object is applied. The repo check and the destination check both fire.
- `idp-platform` is the remaining privileged project. It refuses kinds the tenant bundle does not render (the ConfigMap), and it still accepts every object of a kind the bundle does render (the extra ClusterRole). Kind whitelists draw the boundary; they do not pin object names.
- The Application's own destination namespace is part of the project check. Leaving it empty looks like "apply each object where it says", and Argo CD rejects it instead.
- Self-heal is fast once and then rate-limited. A second widening of `default` within a few minutes of the last repair stayed open for about two minutes here, because the controller backs off repeated syncs to the same revision. A hard refresh does not bypass that.

## LESSON

A wildcard project anywhere in the cluster is a bypass around every tighter project. The install default is that wildcard, so it has to be replaced and then reconciled from Git, or the next reinstall or hand-edit opens it again. Reconciling from Git is a repair, not a guard: under repeated edits, self-heal left the project wide open for about 130 s each time. Preventing the edit (Argo CD and Kubernetes RBAC on AppProjects) is what closes that window. The Application that owns the boundary needs a project of its own, with the destination namespace set, limited to the repos, namespaces and kinds that Application actually renders. Who is allowed to create an Application in that project is a separate control, and this lab does not configure Argo CD's own RBAC.

## LIMITATIONS

- Probe Applications were created as cluster admin. This measures what the projects allow. Who may call the Argo CD API is measured in [Experiment 08](../08-argocd-rbac/README.md).
- `idp-platform` can create any ClusterRole and can edit tenant NetworkPolicies, RoleBindings, quotas and AppProjects. Restricting those by object name was not attempted. AppProject has no name whitelist.
- Self-heal was timed six times on one cluster, all with a 30 s gap between trials. Longer gaps (letting the backoff reset) and the backoff settings themselves were not varied. The poll interval is 2 s, so trial 1's 3 s is "within about one poll", not a sub-second measurement.
- The backoff explanation comes from the controller's log message and the 162 s spacing of its syncs. The backoff formula was not read from Argo CD's source for this version.
- During the measurement, `idp-tenants` tracked branch `exp07-lock-default-project` at `30c7599` so Argo CD could read the lock before it was on `main`. It has to be pointed back at `main` once this change is merged. The service Applications were already on `main`.
- The ClusterRole probe grants nothing (`rules: []`). It shows that creation is allowed, not that a privileged role was installed. The script's stored sync message is cut at 160 characters.
