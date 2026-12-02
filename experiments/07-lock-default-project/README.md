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
- Seconds from a hard refresh until `default.spec.sourceRepos` is `[]` again, after it was patched to `["*"]`.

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

[`heal.jsonl`](results/heal.jsonl). Each trial patched `default.spec.sourceRepos` to `["*"]`, set a hard refresh on `idp-tenants`, and polled every 2 s. `sourceRepos` was `[]` again after **2 s** and **54 s**. Both trials ended with the rendered whitelist still in place (`locked.idp.local/Nothing`) and `idp-tenants` `Synced/Healthy`. The 54 s trial is not a fluke to drop: the same procedure produced both numbers, and this run does not explain the gap.

## INTERPRETATION

- The per-team projects do not matter for an Application that is allowed to use `default`. On this cluster that Application created a ClusterRole and wrote a ConfigMap into another team's namespace in one sync.
- Locking `default` closes that path at spec validation, before any object is applied. The repo check and the destination check both fire.
- `idp-platform` is the remaining privileged project. It refuses kinds the tenant bundle does not render (the ConfigMap), and it still accepts every object of a kind the bundle does render (the extra ClusterRole). Kind whitelists draw the boundary; they do not pin object names.
- The Application's own destination namespace is part of the project check. Leaving it empty looks like "apply each object where it says", and Argo CD rejects it instead.

## LESSON

A wildcard project anywhere in the cluster is a bypass around every tighter project. The install default is that wildcard, so it has to be replaced and then reconciled from Git, or the next reinstall or hand-edit opens it again. The Application that owns the boundary needs a project of its own, with the destination namespace set, limited to the repos, namespaces and kinds that Application actually renders. Who is allowed to create an Application in that project is a separate control, and this lab does not configure Argo CD's own RBAC.

## LIMITATIONS

- Probe Applications were created as cluster admin. This measures what the projects allow. Who may call the Argo CD API is measured in [Experiment 08](../08-argocd-rbac/README.md).
- `idp-platform` can create any ClusterRole and can edit tenant NetworkPolicies, RoleBindings, quotas and AppProjects. Restricting those by object name was not attempted. AppProject has no name whitelist.
- Self-heal was timed twice (2 s and 54 s) on one cluster. The poll interval is 2 s, so the first trial is "within one poll after the first check", not a sub-second measurement.
- During the measurement, `idp-tenants` tracked branch `exp07-lock-default-project` at `30c7599` so Argo CD could read the lock before it was on `main`. It has to be pointed back at `main` once this change is merged. The service Applications were already on `main`.
- The ClusterRole probe grants nothing (`rules: []`). It shows that creation is allowed, not that a privileged role was installed. The script's stored sync message is cut at 160 characters.
