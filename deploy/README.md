# Deploying to Google Cloud (GKE + Cloud SQL + Argo CD)

```
                    ┌─ auth.sudokey.in ─► Keycloak (GKE) ──┐
Internet ─► Google HTTPS LB (static IP, managed TLS)        ├─► Cloud SQL Postgres (private IP)
                    └─ workflow.sudokey.in ──► Angular UI (GKE)  │      dbs: keycloak, workflow
                         └─ /api ─────► FastAPI (later) ────┘
GitHub push ─► Actions builds images ─► Artifact Registry
            └► commits new tag to deploy/k8s ─► Argo CD syncs the cluster
```

Region: `asia-south1` (Mumbai). Everything lives in one GCP project.

## Layout

| Path | What |
|---|---|
| `gcp/setup.sh` | One-time bootstrap: APIs, VPC peering, Cloud SQL, Artifact Registry, GKE, static IP, GitHub OIDC, secrets, Argo CD |
| `k8s/` | Kustomize app: Keycloak, UI, Ingress, managed certificate |
| `k8s/keycloak/realm-workflow-engine.json` | Production realm (HTTPS URLs, no test users). The dev realm in `keycloak/` is for docker-compose only |
| `argocd/workflow-app.yaml` | Argo CD Application that watches `deploy/k8s` on `main` |
| `../.github/workflows/deploy.yml` | Builds and pushes images, bumps the tag |

## First deploy

1. **Create a GCP project** with billing enabled, and open **Cloud Shell**.
2. **Run the bootstrap** (about 20 minutes, mostly waiting on Cloud SQL and GKE):
   ```bash
   git clone https://github.com/Salman9193/workflow && cd workflow
   PROJECT_ID=<your-project-id> ./deploy/gcp/setup.sh
   ```
   It prints the load-balancer IP, three GitHub variables and the Keycloak admin password. Save them.
3. **DNS**: at your sudokey.in DNS provider, add A records `auth` and `workflow` pointing to the printed IP.
4. **GitHub**: Settings → Secrets and variables → Actions → **Variables**. Add `GCP_PROJECT_ID`, `GCP_WIF_PROVIDER` and `GCP_SA_EMAIL`.
5. **Build images**: push to `main`, or run *Build and deploy* from the Actions tab. When it's done, `deploy/k8s/kustomization.yaml` holds real image names.
6. **Hand over to Argo CD**:
   ```bash
   kubectl apply -f deploy/argocd/workflow-app.yaml
   kubectl -n workflow get pods,ingress,managedcertificate -w
   ```
   The certificate goes `Provisioning` → `Active` within about 15–60 minutes of DNS resolving. Until then HTTPS fails, which is expected.
7. Open `https://auth.sudokey.in/admin` and log in with the bootstrap admin. Create a permanent admin and delete the bootstrap one. In the `workflow-engine` realm, create real users and assign roles.
8. Open `https://workflow.sudokey.in`.

## Day to day

- Change code → push to `main` → Actions builds and commits the tag → Argo CD rolls it out. Nothing else to do.
- Argo CD UI: `kubectl -n argocd port-forward svc/argocd-server 8080:443` → https://localhost:8080 (user `admin`, password from the `argocd-initial-admin-secret` secret).
- Realm file changes only apply to a **new** realm. Keycloak skips importing a realm that already exists, so change live realms in the admin console.

## Adding the FastAPI backend

1. Add `backend/` with a Dockerfile, plus a build step in `deploy.yml` that mirrors the UI step.
2. Add `deploy/k8s/api/deployment.yaml` (Service `workflow-api`, port name `http`) and list it in `kustomization.yaml`.
3. Uncomment the `/api` path in `k8s/ingress.yaml`. The UI already sends the Keycloak bearer token to `https://workflow.sudokey.in/api`.
4. Database: `workflow` already exists on the Cloud SQL instance. Create a user (`gcloud sql users create workflow --instance=workflow-pg --password=...`) and a `workflow-db` secret, the same way `keycloak-db` is created in `setup.sh`.
5. Validate tokens against `https://auth.sudokey.in/realms/workflow-engine` (JWKS at `/protocol/openid-connect/certs`). Check the `realm_access.roles` claim.

## Rough monthly cost

The GKE control plane is covered by the free tier. You pay for one e2-standard-2 node, Cloud SQL `db-g1-small`, the HTTPS load balancer and a little storage. Check the [pricing calculator](https://cloud.google.com/products/calculator) for current Mumbai prices.

## Hardening later

- External Secrets Operator + Secret Manager, instead of hand-made Kubernetes secrets
- Keycloak `replicas: 2` (clustering uses the database via the default `jdbc-ping` stack)
- Cloud Armor rate limiting on `auth.sudokey.in`
- Restrict `/admin` on `auth.sudokey.in` (Cloud Armor IP allowlist, or a separate admin hostname)
