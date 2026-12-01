# Module 06: Helm Packaging & Release Lifecycle

Package the running platform as one Helm chart, install it into a clean namespace, and practise the release lifecycle: history, upgrade, rollback, uninstall and reinstall. `infra/k8s/` stays untouched as the reference implementation.

---

## 1. What this module adds

| Path | Purpose |
|---|---|
| `infra/helm/coffee-platform/Chart.yaml` | Chart metadata (`coffee-platform` 0.1.0) |
| `infra/helm/coffee-platform/values.yaml` | Every knob the chart exposes |
| `infra/helm/coffee-platform/templates/` | ConfigMap, PostgreSQL, Kafka, the three services, the frontend, Ingress, HPA and PDB |
| `scripts/module-06-smoke-test.ps1` | Automated verification of the chart and the release |
| `scripts/module-06-release-drills.ps1` | Interactive upgrade / rollback / uninstall / reinstall walkthrough |

The chart produces the same objects as `infra/k8s/`, with the same names and the same security context, except the Namespace (`--create-namespace` handles it) and the `postgres-credentials` Secret (created out of band; see Section 3). The remaining differences are Helm's ownership labels and the release history.

## 2. Chart layout

```
infra/helm/coffee-platform/
├── Chart.yaml
├── values.yaml
└── templates/
    ├── _helpers.tpl          # app.kubernetes.io/part-of + Helm labels
    ├── configmap.yaml        # app-config
    ├── postgres.yaml         # Service + StatefulSet (Secret is external)
    ├── kafka.yaml            # Service + StatefulSet
    ├── order-service.yaml    # Deployment + Service
    ├── payment-service.yaml  # Deployment
    ├── print-service.yaml    # Deployment
    ├── frontend.yaml         # Deployment + Service
    ├── ingress.yaml          # coffee-platform Ingress
    ├── hpa.yaml              # order-service HPA
    ├── pdb.yaml              # order-service PDB
    └── NOTES.txt
```

Resource names are intentionally **not** release-prefixed. The services address each other by DNS name (`postgres`, `kafka`), and the Ingress points at fixed Service names. One release per namespace is the supported model, which is all this lab needs.

## 3. What is parameterized

| Setting | Values key |
|---|---|
| Image repository and tag (each workload) | `orderService.image`, `paymentService.image`, `printService.image`, `frontend.image`, `postgres.image`, `kafka.image` |
| Replicas (application Deployments) | `paymentService.replicas`, `printService.replicas`, `frontend.replicas` (order-service is HPA-managed) |
| CPU and memory | `<component>.resources.requests` / `.limits` |
| Container and Service ports (application services) | `<component>.port` |
| PostgreSQL / Kafka connection strings | `config.dbUrl`, `config.kafkaBootstrapServers` |
| HPA target and bounds | `orderService.autoscaling.*` |
| PDB budget | `orderService.podDisruptionBudget.minAvailable` |
| Ingress class, host and paths | `ingress.className`, `ingress.host`, `ingress.paths` (backend ports follow the service ports) |

The Ingress host defaults to `""`, which matches every hostname — the same behaviour as the reference manifest. Set `ingress.host` to a DNS name to scope the rules.

The data plane runs one PostgreSQL and one Kafka pod. Multi-node PostgreSQL or Kafka needs cluster-specific configuration, so those replica counts are fixed in the templates rather than exposed as knobs that would silently break.

`order-service` is the exception for replicas: its HPA owns `spec.replicas`, so the Deployment template sets none. Keeping a replica count there would make Helm 4 upgrades and rollbacks conflict with the autoscaler under server-side apply, and would fight it at steady state. `orderService.autoscaling` controls the floor and ceiling.

The application ports in `<component>.port` reach the containers via `SERVER_PORT` (Spring Boot) and drive the Services, probes and Ingress. The frontend's `8080` is baked into its nginx image. The PostgreSQL (5432) and Kafka (9092) ports are fixed in the templates, like the data-plane replica counts, because the single-node configuration assumes them.

Storage sizes (`postgres.storage`, `kafka.storage`) apply at install time. `volumeClaimTemplates` are immutable on a running StatefulSet, so changing them later requires deleting the StatefulSet and its PVC (losing the data).

### Secrets

The chart does **not** create `postgres-credentials`. Credentials never enter `values.yaml` or the release history. Create the Secret in the namespace first (Section 4) and the chart references it by name via `postgres.existingSecret`. `helm uninstall` leaves the Secret and the StatefulSet PVCs in place; reinstalling reuses both.

## 4. Install

Requires Helm 4 on `PATH`. `scripts/setup-env.ps1` installs it with winget if it is missing, and CI installs it with `azure/setup-helm`.

The raw manifests must not coexist with the chart: both define objects with the same names, and Helm refuses to adopt objects it does not own. Switch the namespace over once, keeping the namespace, the credentials Secret and the persistent volumes:

```powershell
kubectl delete deployment,statefulset,service,ingress,hpa,pdb,configmap --all -n k8s-lab
```

On a fresh cluster, create the namespace and the Secret first (the literal exists only in this command, never in the chart):

```powershell
kubectl create namespace k8s-lab --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic postgres-credentials -n k8s-lab `
  --from-literal=POSTGRES_DB=coffee `
  --from-literal=POSTGRES_USER=coffee `
  --from-literal=POSTGRES_PASSWORD=coffee-local-password `
  --dry-run=client -o yaml | kubectl apply -f -
```

Install the release and wait for the workloads:

```powershell
helm upgrade --install coffee-platform infra/helm/coffee-platform -n k8s-lab --create-namespace
kubectl rollout status statefulset/postgres -n k8s-lab --timeout=300s
kubectl rollout status statefulset/kafka -n k8s-lab --timeout=300s
kubectl rollout status deployment/order-service -n k8s-lab --timeout=300s
```

`helm upgrade --install` is idempotent: the first run creates revision 1, later runs create a new revision.

## 5. Release lifecycle

Show the release and its history:

```powershell
helm list -n k8s-lab
helm history coffee-platform -n k8s-lab
```

Upgrade a knob and confirm the cluster follows the values file:

```powershell
helm upgrade coffee-platform infra/helm/coffee-platform -n k8s-lab `
  --set paymentService.replicas=2
kubectl get deployment payment-service -n k8s-lab
helm history coffee-platform -n k8s-lab
```

Revision 2 is now the deployed one. Roll back to the first revision:

```powershell
helm rollback coffee-platform 1 -n k8s-lab --wait
kubectl get deployment payment-service -n k8s-lab
helm history coffee-platform -n k8s-lab
```

The rollback creates revision 3 with revision 1's values; `payment-service` returns to one replica.

Uninstall and reinstall:

```powershell
helm uninstall coffee-platform -n k8s-lab
kubectl get secret,pvc -n k8s-lab
helm upgrade --install coffee-platform infra/helm/coffee-platform -n k8s-lab --create-namespace
```

`helm uninstall` removes the release's objects. The `postgres-credentials` Secret and the `data-postgres-0` / `data-kafka-0` PVCs survive, so the reinstall mounts the same data. `scripts/module-06-release-drills.ps1` walks through all of this with confirmation prompts.

## 6. Verification

```powershell
.\scripts\module-06-smoke-test.ps1
```

The smoke test checks `helm lint` and `helm template`, the deployed release, every workload's Ready replicas, the Ingress/HPA/PDB, and an order that reaches `PRINTED` through the Ingress. Then run the drills:

```powershell
.\scripts\module-06-release-drills.ps1
```

Expected results: `helm lint` and `helm template` succeed; `helm history` gains a revision for the upgrade and another for the rollback; the rollback restores the previous replica count; the uninstall removes the release while the Secret and PVCs remain; the reinstall reproduces the same pods and data.

## 7. Chart versus raw manifests

`infra/k8s/` remains the canonical, readable definition of each object. The chart is the deployment path: Module 7 validates the raw manifests statically in CI but deploys only through Helm. When the chart and a raw manifest disagree, treat the raw manifest as the source of truth and port the change into `values.yaml` or `templates/`.
