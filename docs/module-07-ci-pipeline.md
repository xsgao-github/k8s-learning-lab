# Module 07: CI Pipeline (GitHub Actions)

Run the full path proved in Modules 1–6 on an ephemeral `kind` cluster: build and test the code, build the four images, deploy the Helm chart, and verify an order reaches `PRINTED` through the Ingress. The raw manifests are validated statically but never applied — Helm is the only deployment path.

---

## 1. What this module adds

| Path | Purpose |
|---|---|
| `.github/workflows/ci.yml` | Runs on every `push` and `pull_request` on `ubuntu-latest` |
| `scripts/smoke-test.sh` | Places an order through the Ingress and waits for `PRINTED`; CI and the local cluster use the same script |

## 2. Pipeline stages

| Step | What it proves |
|---|---|
| `mvn -q verify` | Unit tests and the reactor build pass (Maven cache from `setup-java`) |
| `helm lint` / `helm template` | The chart is valid and renders |
| `docker build` × 4 | Images build, tagged with the full commit SHA |
| Create kind cluster | `infra/kind-config.yaml` provides an `ingress-ready` worker with host ports 80/443 |
| `kubectl apply --dry-run=client -f infra/k8s/` | Reference manifests still decode and validate — nothing is created |
| Install ingress-nginx | Kind provider manifest, controller pinned to the `ingress-ready` node |
| `kind load docker-image` | The ephemeral nodes get the images without a registry |
| Create namespace + Secret | Same out-of-band `postgres-credentials` contract as Module 6 |
| `helm upgrade --install` | The only deployment path; image tags come from the commit SHA |
| `kubectl rollout status` | Every StatefulSet and Deployment becomes Ready |
| Verify deployed image tags | Each Deployment runs `${{ github.sha }}` |
| `scripts/smoke-test.sh` | Order flow through the Ingress ends in `PRINTED` |

## 3. Design notes

**Raw manifests after cluster creation.** `kubectl apply --dry-run=client` still performs API discovery, so it needs a reachable cluster even though it creates nothing. The step therefore runs after `kind` is up. No raw manifest is ever applied.

**Immutable image tags.** Images are tagged with `${{ github.sha }}` and the chart receives that tag through `--set-string`. `latest` is never used, so the deployed tag identifies the commit and the rollout is triggered by a real spec change.

**No registry.** A GitHub-hosted runner has no registry credentials, and `kind` cannot pull from the host's Docker daemon. `kind load docker-image` copies the four images into the node containers. The chart's `imagePullPolicy: IfNotPresent` then uses them.

**External Secret.** As in Module 6, the chart references `postgres-credentials` but never templates it. The workflow creates the Secret in the ephemeral namespace; the password is a throwaway lab value, already present in `infra/k8s/postgres.yaml`.

**Pinned tools and a job timeout.** Helm `v4.3.2`, kind `v0.33.0` and kubectl `v1.37.1` are pinned; the job has `timeout-minutes: 30`. A `concurrency` group keyed on the workflow and ref cancels an in-progress run when a newer commit arrives on the same branch or pull request. The ingress-nginx manifest uses the same `main` URL as `scripts/setup-env.ps1`, so local and CI follow one path.

**Failure diagnostics.** A final `if: failure()` step prints pods, descriptions, events, pod logs, and the ingress controller's state, so a red run is debuggable without re-running it.

## 4. Verification

Push to `main` (or open a pull request) and watch the **Actions** tab. A successful run ends with:

```
PASS: platform reachable (5 products)
PASS: placed order <uuid>
PASS: order <uuid> reached PRINTED
```

The `Verify the deployed image tags` step prints each Deployment's image and fails if any tag differs from the commit SHA.

To prove the failure paths:

- Break a unit test (for example, change an expected value in `PaymentProcessorTest`) — the run fails at `Run tests`, before any cluster exists.
- Break a readiness probe path in `infra/helm/coffee-platform/templates/*.yaml` — the run fails at `Wait for rollouts`, and the dump shows the failing pod.

The same smoke test runs locally against the kind cluster from Modules 2–6:

```powershell
bash scripts/smoke-test.sh
```

## 5. Limits

The job is entirely ephemeral: the cluster and images disappear when it finishes. Nothing is pushed to a registry, so this workflow cannot feed a cluster outside the runner. Module 8 handles continuous deployment from Git; adding a registry push is a later, deliberate change.
