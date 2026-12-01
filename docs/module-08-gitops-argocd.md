# Module 08: GitOps with Argo CD

Deploy the Helm chart from Git with Argo CD. The lab runs two environments on the same kind cluster:

| Environment | Namespace | Argo tracks | Deploys when | Access |
|---|---|---|---|---|
| `coffee-dev` (Application `coffee-dev`) | `coffee-dev` | `main` | Any push/merge to `main` | `Host: dev.coffee.local` |
| `coffee-prod` (Application `coffee-prod`) | `k8s-lab` | `release` | A `v*` tag promotes `release` | `http://localhost` (Ingress host `localhost`) |

CI (Module 7) remains the validation gate: tests, chart lint, ephemeral smoke test. It never deploys to this cluster. Argo CD is the only deployment path. After the handover, changes to objects Argo manages — `helm upgrade`, `kubectl edit`, a manual scale — are drift that Argo reverts; objects Argo does not manage, such as a ConfigMap you create by hand, are left alone.

## 1. What this module adds

| Path | Purpose |
|---|---|
| `infra/gitops/dev-application.yaml` | Application for `coffee-dev`, tracking `main` |
| `infra/gitops/prod-application.yaml` | Application for `k8s-lab`, tracking `release` |
| `infra/gitops/envs/dev/values.yaml` | Dev overrides: hostname, smaller HPA/frontend |
| `infra/gitops/envs/prod/values.yaml` | Prod overrides |
| `.github/workflows/promote.yml` | On a `v*` tag, moves the `release` branch to the tagged commit |

Both Applications use two sources: the chart at `infra/helm/coffee-platform` and a `$values` ref to the repository, so environment values stay outside the chart. Argo renders the chart with `helm template` and applies the manifests; it does not create Helm releases, so `helm history` no longer describes the deployment — Git and Argo's Application history do.

## 2. Install Argo CD

```powershell
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply --server-side -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl wait --for=condition=Available deployment --all -n argocd --timeout=300s
```

Open the UI with a port-forward (no Ingress for Argo):

```powershell
kubectl port-forward svc/argocd-server -n argocd 8080:443
# user: admin
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | % { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_)) }
```

## 3. Hand over ownership

The platform currently runs as the Helm release `coffee-platform` in `k8s-lab`. Create the dev namespace and Secret, then remove the Helm release so Argo is the only owner. The `postgres-credentials` Secret and the StatefulSet PVCs are not owned by Helm and survive.

```powershell
kubectl create namespace coffee-dev --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic postgres-credentials -n coffee-dev `
  --from-literal=POSTGRES_DB=coffee `
  --from-literal=POSTGRES_USER=coffee `
  --from-literal=POSTGRES_PASSWORD=coffee-local-password `
  --dry-run=client -o yaml | kubectl apply -f -

helm uninstall coffee-platform -n k8s-lab
```

Production tracks `release`, which the promotion workflow creates or updates. From `main`, create and push the first tag:

```powershell
git tag v0.1.0
git push origin v0.1.0
```

Wait for the **Promote** workflow to finish, then apply both Applications:

```powershell
kubectl apply -f infra/gitops/dev-application.yaml
kubectl apply -f infra/gitops/prod-application.yaml
```

Argo reconciles every three minutes. To check without waiting:

```powershell
kubectl -n argocd get applications
kubectl -n argocd annotate application coffee-dev argocd.argoproj.io/refresh=normal --overwrite
```

## 4. Promotion

Development follows `main`, so merging to `main` deploys to `coffee-dev`.

Production follows `release`. The `Promote` workflow runs on tags and only moves the branch:

```powershell
git tag v0.2.0
git push origin v0.2.0
```

Argo then deploys that commit to `coffee-prod`. The workflow never talks to the cluster.

Tags are immutable. Use a new version for every promotion; re-pushing an existing tag does not trigger the workflow.

Roll back by promoting an older commit with a new tag, or by reverting the change and promoting the revert.

The `promote` job verifies that the tag is an ancestor of `main`, so a tag on an unmerged branch cannot reach production. The job also runs in the `production` GitHub Environment. To make the gate real:

- add required reviewers to the `production` Environment (Settings → Environments);
- protect the `release` branch with a ruleset that blocks direct and force pushes for everyone except the GitHub Actions app, which the workflow needs;
- protect `v*` tags so only maintainers can create them.

Without those settings, anyone who can push a tag or move `release` can deploy to production.

## 5. Demonstrations

**Drift: recreate a deleted resource.**

```powershell
kubectl delete deployment payment-service -n coffee-dev
kubectl -n argocd annotate application coffee-dev argocd.argoproj.io/refresh=normal --overwrite
```

`selfHeal` recreates it within a reconciliation.

**Drift: revert a manual scale.**

```powershell
kubectl scale deployment frontend-web -n coffee-dev --replicas=0
kubectl -n argocd annotate application coffee-dev argocd.argoproj.io/refresh=normal --overwrite
```

The Deployment returns to the replica count in `infra/gitops/envs/dev/values.yaml` (`1`). This is also why the chart omits `replicas` for `order-service`: its HPA owns that field and Argo must not fight it.

**Promotion: change production through Git.**

```powershell
# edit infra/gitops/envs/prod/values.yaml, frontend.replicas: 3
git commit -am "prod: scale frontend to 3"
git push origin main
git tag v0.3.0
git push origin v0.3.0
kubectl -n argocd annotate application coffee-prod argocd.argoproj.io/refresh=normal --overwrite
```

Reverting the commit and promoting it again restores `2`.

**Prune: remove an object from Git.**

Delete a template (for example `infra/helm/coffee-platform/templates/pdb.yaml`), commit and push to `main`. Argo `prune` removes the PDB from `coffee-dev`. Restore the file, commit and push, and the PDB returns.

## 6. Local development without GitOps

Argo only deploys committed code, and it owns `coffee-dev` and `k8s-lab`: a manual `helm upgrade` or `kubectl edit` there is drift and will be reverted. For uncommitted work, deploy the same chart into a **scratch namespace** with Helm. Argo does not manage that namespace, so nothing fights back.

```powershell
# 1. Build only the service you changed, with a throwaway tag.
#    The multi-stage Dockerfile compiles the module itself.
docker build -f order-service/Dockerfile -t order-service:dev-local .
kind load docker-image order-service:dev-local --name k8s-lab

# 2. Create a scratch environment and deploy the chart into it.
kubectl create namespace scratch --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic postgres-credentials -n scratch `
  --from-literal=POSTGRES_DB=coffee `
  --from-literal=POSTGRES_USER=coffee `
  --from-literal=POSTGRES_PASSWORD=coffee-local-password `
  --dry-run=client -o yaml | kubectl apply -f -

helm upgrade --install scratch infra/helm/coffee-platform -n scratch `
  -f infra/gitops/envs/dev/values.yaml `
  --set ingress.host=scratch.coffee.local `
  --set orderService.image.tag=dev-local
kubectl rollout status deployment/order-service -n scratch --timeout=300s

# 3. Run the end-to-end smoke test against it.
$env:HOST_HEADER='scratch.coffee.local'; bash scripts/smoke-test.sh
Remove-Item Env:HOST_HEADER

# 4. Clean up (deletes the scratch PVCs and Secret too).
helm uninstall scratch -n scratch
kubectl delete namespace scratch
```

Notes:

- Use a **new image tag for every build**. Rebuilding the same tag and redeploying does not change the Pod template, so no rollout happens.
- Only the changed service needs rebuilding and `kind load`; the other images come from the node cache.
- The dev values file is reused for its smaller footprint; the `scratch.coffee.local` host keeps this Ingress separate from both environments.
- This is a convenience loop. The authoritative end-to-end check is still CI's ephemeral kind cluster (Module 7), and deployments to `coffee-dev`/`k8s-lab` still go through Git.

## 7. Verification

```powershell
kubectl -n argocd get applications
```

Both Applications should report `Synced` / `Healthy`. Then run the same smoke test against each environment:

```powershell
bash scripts/smoke-test.sh                                        # production via localhost
$env:HOST_HEADER='dev.coffee.local'; bash scripts/smoke-test.sh   # development via Ingress host
```

For the browser, add `127.0.0.1 dev.coffee.local` to the hosts file (or use the `Host` header as above). The UI lists every resource of both Applications.

`$env:HOST_HEADER` persists for the PowerShell session; run `Remove-Item Env:HOST_HEADER` before checking production directly again.

## 8. Consequences

- **One owner.** `helm upgrade` and manual `kubectl` changes to managed objects are drift; Argo reverts them. Use Git for changes.
- **Image tags live in Git.** Argo renders committed values; it never runs `--set`. This lab uses the locally loaded `0.1.0` images. A real pipeline pushes SHA-tagged images to a registry and promotes that tag through the environment values files.
- **The chart never templates credentials.** `postgres-credentials` is created per namespace. The throwaway lab literal lives in `infra/k8s/postgres.yaml` and the CI workflow; a real cluster uses External Secrets or a cloud secret manager.
- **Objects still say "Helm".** Argo renders the chart with Helm, so `helm.sh/chart` and `app.kubernetes.io/managed-by: Helm` remain in the labels even though `helm list` is empty.
- **Both environments run their own PostgreSQL and Kafka.** That is roughly two full stacks on one kind cluster; dev uses reduced replicas and a PDB of `minAvailable: 0` to fit.
- **Git is the source.** Argo only sees pushed commits, so every demonstration requires a push.
