# Internal Developer Platform (Golden Path)

A declarative, zero-operator Kubernetes golden path that converts a concise developer-authored `service.yaml` into policy-validated, security-hardened Helm/Kubernetes manifests for GitOps delivery.

## Control & Data Flow

```mermaid
flowchart LR
    A[services/&lt;svc&gt;/service.yaml] --> B[idp CLI<br/>Pydantic Schema + Policy Guardrails]
    T[teams/&lt;team&gt;.yaml] --> B
    B --> TN[rendered-tenants/&lt;team&gt;/&lt;env&gt;/<br/>namespace, RBAC, quota, NetworkPolicy]
    TN --> E
    B -->|exit 1 on violation| X[Fail Fast in Local Dev / CI]
    B -->|valid| C[Helm Template<br/>platform/charts/web-service]
    C --> D[rendered/&lt;env&gt;/&lt;svc&gt;/<br/>values.yaml + manifests.yaml]
    D --> E[GitHub Actions CI<br/>ruff, pytest, helm lint, drift check, kubeconform]
    E --> F[Argo CD GitOps Sync<br/>local kind: &lt;team&gt;-staging &amp; &lt;team&gt;-prod]
    F --> G[Health &amp; /metrics Verification]
```

## Developer Interface vs. Platform Defaults

| Exposed in `service.yaml` (Developer Intent) | Enforced by Platform (Hidden Safe Defaults) |
| --- | --- |
| `metadata`: `name`, `owner`, `tier` (`critical` \| `standard`) | Standard `app.kubernetes.io/*` + `idp.local/*` ownership labels |
| `runtime`: `image`, immutable `tag` (semver or `sha256:`), non-privileged `port` (`1024–65535`), `healthPath` (readiness, default `/healthz`), `livenessPath` (startup + liveness, default `/livez`), `metricsPath` | `runAsNonRoot: true`, `runAsUser: 10001`, `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`; split readiness (`/healthz`) vs. startup/liveness (`/livez`) probes |
| `sizing`: `profile` (`small` \| `medium` \| `large`), `minReplicas`, `maxReplicas`, `targetCPU` (`50–90`) | Deterministic CPU/memory requests & limits; `RollingUpdate` with `maxUnavailable: 0`; `PodDisruptionBudget` (`minAvailable: 1`) when `minReplicas >= 2`; `HPA` with `scaleDown.stabilizationWindowSeconds: 300` |
| `env` (non-secret key/value pairs) + `secretRefs` (K8s Secret names) | Blocks secret-like keys (`PASSWORD`, `SECRET`, `TOKEN`, `API_KEY`, `PRIVATE_KEY`, `AWS_SECRET`) and credential patterns in `env`; mounts `secretRefs` via `envFrom` |
| `environments.staging` / `environments.prod` overrides | `prod` enforces `minReplicas >= 2` (which also enables automatic `PodDisruptionBudget` generation) |
| `metadata.owner` (must match a `teams/<team>.yaml`) | Deploys only into the owner's tenant namespace `<team>-<env>` (`IDP_OWNER_UNKNOWN` otherwise). Render fails with `IDP_QUOTA_EXCEEDED` if `maxReplicas` + 1 rolling-update surge pod does not fit the team's ResourceQuota |

## Team Tenancy

Each team declares itself once in `teams/<team>.yaml` (identity group, per-environment quota, and which other teams may call it). `idp render-tenants` turns that into one namespace per environment, `<team>-<env>`, containing:

| Object | Effect |
| --- | --- |
| Namespace labels | Pod Security Admission `restricted` (enforce, warn, audit); `idp.local/team`, `idp.local/environment` |
| RoleBinding `team-developer` | Platform ClusterRole `idp-team-developer` for the team's group, in its own namespaces only: read workloads, logs and Secrets; delete pods; exec and port-forward; scale Deployments. NetworkPolicy, quota and LimitRange are read-only and RBAC is not granted at all, so a team cannot loosen its own boundary. Workload specs are changed through Git (Argo CD), not by hand |
| ResourceQuota `team-quota` | CPU/memory requests and limits, pod count; `services.loadbalancers: 0`, `services.nodeports: 0` |
| LimitRange `team-defaults` | Default container requests/limits (small profile) for pods that do not set them |
| NetworkPolicy `default-deny-ingress` + `allow-same-namespace` | Pods accept traffic only from their own namespace |
| NetworkPolicy `allow-from-peer-teams` | Only when `allowIngressFrom` is set: ingress from the listed teams' namespaces in the same environment |

Each team also gets an Argo CD AppProject `team-<team>` (`rendered-tenants/<team>/appproject.yaml`), and the ApplicationSet puts every service Application in its owner's project. The project allows only the team's two namespaces, no cluster-scoped objects, and only the kinds the chart renders (Deployment, Service, HorizontalPodAutoscaler, PodDisruptionBudget). Argo CD enforces this at sync time, independently of CI and the renderer.

Argo CD Application `idp-tenants` syncs `rendered-tenants/` in AppProject `idp-platform` (this repo, the tenant namespaces plus `argocd`, and the tenant-bundle kinds only) with `prune: true`, so renamed or removed RBAC and policies are cleaned up. Namespaces are annotated `argocd.argoproj.io/sync-options: Prune=false`, so deleting a team file never deletes a namespace that still holds workloads. The `default` project is rendered locked: no source repos, no destinations, no cluster kinds, and a namespaced whitelist of a kind nothing uses. Argo CD's install leaves `default` open to every repo and kind; the rendered project replaces that. A local Argo CD account `payments` can get and sync Applications in `team-payments-team` only ([`argocd-rbac-cm.yaml`](gitops/argocd/argocd-rbac-cm.yaml)). It cannot create Applications, and it cannot see another team's project. That policy is the Argo CD API, not Kubernetes RBAC.

### Deterministic Sizing Profiles

| Profile | Requests (CPU / Mem) | Limits (CPU / Mem) |
| --- | --- | --- |
| `small` | `100m` / `128Mi` | `250m` / `256Mi` |
| `medium` | `250m` / `256Mi` | `500m` / `512Mi` |
| `large` | `500m` / `512Mi` | `1000m` / `1Gi` |

## Repository Structure

```text
apps/
  payments-api/           # Minimal stdlib HTTP service (/, /livez, /healthz, /work, /metrics) + non-root Dockerfile
platform/
  cli/                    # Python 3.11+ idp CLI (schema, policy, renderer, pytest)
  charts/web-service/     # Standardized golden-path Helm chart
  kind/                   # Local kind cluster config, bootstrap.sh, install-metrics-server.sh, teardown.sh
gitops/
  argocd/                 # Tenants Application, annotation-tracking ConfigMap, and GitOps ApplicationSet
teams/                    # TeamSpec per team: group, quota per environment, allowed callers
services/
  payments-api/           # Golden-path service.yaml owned by payments-team
  ledger-api/             # Golden-path service.yaml owned by ledger-team
rendered/
  <env>/<service>/        # Deterministic rendered Helm values & K8s manifests
rendered-tenants/
  <team>/<env>/           # Tenant namespace bundle (namespace, RBAC, quota, LimitRange, NetworkPolicy)
experiments/
  01-config-validation/   # Guardrail proof + invalid fixtures
  02-deployment-health/   # Healthy vs. failed rollout experiment & runner script
  03-fixed-replicas-vs-hpa/ # Open-loop load client, runner, raw results
  04-gitops-revert-rollback/ # Live Argo CD selfHeal vs. git revert rollback experiment & results
  05-tenant-isolation/       # Shared namespace vs. per-team tenant namespaces (RBAC, NetworkPolicy, quota)
```

## Quick Start

```bash
# Install CLI + dev tools
make sync

# Run full validation, lint, test, helm lint, render drift check (services and tenants), and schema check
# (schema check needs kubeconform v0.8.0 on PATH; CI installs it checksum-verified)
make check

# Inspect CLI output on valid and invalid configs
uv run --project platform/cli idp validate services/payments-api/service.yaml --env all
uv run --project platform/cli idp validate experiments/01-config-validation/invalid-latest-tag.yaml --format json
```

## Controlled Platform Experiments

| # | Experiment | Status | Summary |
| --- | --- | --- | --- |
| 01 | [Config Validation & Policy Guardrails](experiments/01-config-validation/README.md) | **Complete** | Proves valid config passes (`exit 0`), 4 invalid fixtures fail with exact violation codes (`exit 1`), and parse errors isolate to `exit 2`. |
| 02 | [Failed Rollouts Behind a Service (Readiness vs. Liveness)](experiments/02-deployment-health/README.md) | **Complete** | In-cluster traffic through the Service stayed at 625/625 OK during readiness-failure and bad-image rollouts on `kind`; the failing pod stayed not-ready with 0 restarts. Pointing liveness at `/healthz` instead caused 2 restarts in 90 s. |
| 03 | [Fixed Replicas vs. HPA Under Open-Loop CPU Load](experiments/03-fixed-replicas-vs-hpa/README.md) | **Complete** | At 60 req/s (2 replicas cleanly serve ~40), fixed replicas failed 23–25% of requests across 3 runs and the pods took liveness restarts. The HPA scaled to 6 within 14–29 s and errors fell to 1.2–2.7%, all within the first 40 s. Scale-down came ~290 s after CPU dropped. |
| 04 | [Imperative Rollback vs. GitOps `git revert` Under Argo CD `selfHeal`](experiments/04-gitops-revert-rollback/README.md) | **Complete** | Live Argo CD `v2.14.2` on `kind`: `kubectl rollout undo` was reverted by `selfHeal` in **1 s** (both trials), while `git revert` reached `Synced / Healthy` in **173 s** under default 3-min polling and **5 s** with `refresh=hard`; in-cluster availability stayed 100% (2700/2700 OK). |
| 05 | [Shared Environment Namespace vs. Tenant Namespaces](experiments/05-tenant-isolation/README.md) | **Complete** | Live on `kind`, as an impersonated payments developer: in a shared namespace, reading/scaling/deleting/exec-ing the other team's resources was ALLOWED and cross-team traffic REACHABLE; with platform-rendered tenant namespaces all four API checks were DENIED, payments → ledger traffic BLOCKED (only the declared ledger → payments peer allowed), and a 10-replica runaway stopped at **5/10** pods on the 6-pod quota. Gap found: `edit` can delete the team's own NetworkPolicy; Argo CD self-heal recreated it in **0.6–5.7 s**. |
| 06 | [`edit` + `default` Project vs. Team Role + Per-Team AppProjects](experiments/06-team-role-and-projects/README.md) | **Complete** | Live on `kind`: replacing `edit` with `idp-team-developer` turned NetworkPolicy delete/create, Deployment create/patch and Secret create from **yes** to **no**, while logs, exec, pod delete and scale stayed allowed. In project `team-payments-team`, an Application aimed at ledger's namespace was refused with `InvalidSpecError`, and one deploying the tenant bundle into payments' own namespace failed on **7/7** objects ("not permitted in project"). Migration pruned `team-edit` without recreating namespaces; all apps `Synced/Healthy`. |
| 07 | [Wildcard `default` Project vs. Locked Default and `idp-platform`](experiments/07-lock-default-project/README.md) | **Complete** | Live on `kind`: an Application in the install `default` project created a ClusterRole and a ConfigMap in another team's namespace in one sync. After `default` was replaced by the rendered lock, the same Application was refused with `InvalidSpecError` and created nothing. `idp-platform` refused the ConfigMap and still allowed the ClusterRole. `idp-tenants` with destination namespace `argocd` stayed `Synced/Healthy`; the namespace UID did not change. A hand-widened `default` was restored by self-heal in 3 s once, then about 130 s on each of five repeats 30 s apart: Argo CD backs off repeated self-heal syncs to the same revision. |
| 08 | [Argo CD API Access Before and After a Team Role](experiments/08-argocd-rbac/README.md) | **Complete** | Live against Argo CD v2.14.2: local account `payments` with no role was denied 12/12 `can-i` checks and real get, sync, and create (exit 20). After the role, get and sync of `team-payments-team` Applications and get of that project were allowed; ledger, `idp-tenants`, create, update, and delete stayed denied. The create did not leave an Application. kubectl as the payments developer stayed `no` for Application create and get in both runs. |

## Architecture Tradeoffs

- **Render-time CLI over Kubernetes Operator**: Rendering manifests into `rendered/` produces auditable Git diffs, uses standard Helm/Kubernetes primitives, and avoids custom controller operational blast radius.
- **No Backstage clone / No Service Mesh**: Focuses strictly on the declarative contract, policy boundary, and GitOps control loop rather than UI scaffolding or L7 proxy overhead.
- **Staging vs. Prod Parity**: A single `service.yaml` defines shared runtime intent while environment overlays control sizing and non-secret config, keeping environment drift explicit and reviewable.

## Security Model & Limitations

- **Secrets Boundary**: Secret values never enter Git; only Kubernetes `Secret` object references (`secretRefs`) are declared. Secret provisioning happens out-of-band in the cluster (see `SECURITY.md`).
- **Known Limitations**:
  - Current milestone validates/renders deterministic manifests, enforces `restricted` PSS on local `kind`, reconciles live via Argo CD `v2.14.2`, and proves Experiments 01–04.
  - No custom escape-hatch Helm override block is exposed yet to keep security defaults strictly non-overridable.
  - CPU-only HPA targeting (`targetCPU`); custom/RPS metrics require a metrics adapter outside this baseline scope.
