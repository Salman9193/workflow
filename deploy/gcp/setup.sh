#!/usr/bin/env bash
# One-time GCP bootstrap for the workflow engine.
# Run it in Google Cloud Shell (gcloud + kubectl preinstalled), from the repo root:
#   PROJECT_ID=my-project ./deploy/gcp/setup.sh
# Safe to re-run: steps that already exist are skipped.
set -euo pipefail

: "${PROJECT_ID:?Set PROJECT_ID to your GCP project ID}"
REGION="${REGION:-asia-south1}"        # Mumbai
ZONE="${ZONE:-asia-south1-a}"
CLUSTER="${CLUSTER:-workflow}"
SQL_INSTANCE="${SQL_INSTANCE:-workflow-pg}"
SQL_TIER="${SQL_TIER:-db-g1-small}"     # shared core, 1.7 GB; use db-custom-1-3840 for real load
GITHUB_REPO="${GITHUB_REPO:-Salman9193/workflow}"

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
exists() { "$@" >/dev/null 2>&1; }

gcloud config set project "$PROJECT_ID" >/dev/null
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"

step "Enabling APIs"
gcloud services enable \
  compute.googleapis.com container.googleapis.com sqladmin.googleapis.com \
  servicenetworking.googleapis.com artifactregistry.googleapis.com \
  iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com

step "Private service access (lets GKE reach Cloud SQL on a private IP)"
exists gcloud compute addresses describe google-managed-services-default --global ||
  gcloud compute addresses create google-managed-services-default \
    --global --purpose=VPC_PEERING --prefix-length=16 --network=default
gcloud services vpc-peerings connect --service=servicenetworking.googleapis.com \
  --ranges=google-managed-services-default --network=default 2>/dev/null ||
  gcloud services vpc-peerings update --service=servicenetworking.googleapis.com \
    --ranges=google-managed-services-default --network=default --force

step "Cloud SQL for PostgreSQL ($SQL_TIER, private IP only, daily backups + PITR)"
if ! exists gcloud sql instances describe "$SQL_INSTANCE"; then
  gcloud sql instances create "$SQL_INSTANCE" \
    --database-version=POSTGRES_17 --edition=ENTERPRISE --tier="$SQL_TIER" \
    --region="$REGION" --network=default --no-assign-ip \
    --storage-type=SSD --storage-size=10 --storage-auto-increase \
    --backup-start-time=20:30 --enable-point-in-time-recovery \
    --deletion-protection
fi
exists gcloud sql databases describe keycloak --instance="$SQL_INSTANCE" ||
  gcloud sql databases create keycloak --instance="$SQL_INSTANCE"
# Database for the FastAPI backend (kept separate from Keycloak's)
exists gcloud sql databases describe workflow --instance="$SQL_INSTANCE" ||
  gcloud sql databases create workflow --instance="$SQL_INSTANCE"

DB_IP="$(gcloud sql instances describe "$SQL_INSTANCE" --format='value(ipAddresses[0].ipAddress)')"

step "Artifact Registry (Docker images)"
exists gcloud artifacts repositories describe workflow --location="$REGION" ||
  gcloud artifacts repositories create workflow --repository-format=docker --location="$REGION"

step "Least-privilege service account for GKE nodes"
NODE_SA="gke-nodes@${PROJECT_ID}.iam.gserviceaccount.com"
exists gcloud iam service-accounts describe "$NODE_SA" ||
  gcloud iam service-accounts create gke-nodes --display-name="GKE nodes"
for role in roles/logging.logWriter roles/monitoring.metricWriter roles/monitoring.viewer \
            roles/stackdriver.resourceMetadata.writer roles/artifactregistry.reader; do
  gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$NODE_SA" \
    --role="$role" --condition=None >/dev/null
done

step "GKE zonal Standard cluster (control plane covered by the GKE free tier)"
if ! exists gcloud container clusters describe "$CLUSTER" --zone "$ZONE"; then
  gcloud container clusters create "$CLUSTER" --zone "$ZONE" \
    --release-channel=regular --network=default --enable-ip-alias \
    --machine-type=e2-standard-2 --disk-type=pd-balanced --disk-size=50 \
    --num-nodes=1 --enable-autoscaling --min-nodes=1 --max-nodes=3 \
    --service-account="$NODE_SA" --workload-pool="${PROJECT_ID}.svc.id.goog" \
    --enable-shielded-nodes --shielded-secure-boot --shielded-integrity-monitoring
fi
gcloud container clusters get-credentials "$CLUSTER" --zone "$ZONE"

step "Static IP + TLS policy for the load balancer"
exists gcloud compute addresses describe workflow-ip --global ||
  gcloud compute addresses create workflow-ip --global
exists gcloud compute ssl-policies describe workflow-tls ||
  gcloud compute ssl-policies create workflow-tls --profile=MODERN --min-tls-version=1.2
LB_IP="$(gcloud compute addresses describe workflow-ip --global --format='value(address)')"

step "GitHub Actions -> GCP via Workload Identity Federation (no JSON keys)"
CI_SA="github-deployer@${PROJECT_ID}.iam.gserviceaccount.com"
exists gcloud iam service-accounts describe "$CI_SA" ||
  gcloud iam service-accounts create github-deployer --display-name="GitHub Actions deployer"
gcloud artifacts repositories add-iam-policy-binding workflow --location="$REGION" \
  --member="serviceAccount:$CI_SA" --role=roles/artifactregistry.writer >/dev/null
exists gcloud iam workload-identity-pools describe github --location=global ||
  gcloud iam workload-identity-pools create github --location=global --display-name="GitHub"
exists gcloud iam workload-identity-pools providers describe github-oidc \
    --location=global --workload-identity-pool=github ||
  gcloud iam workload-identity-pools providers create-oidc github-oidc \
    --location=global --workload-identity-pool=github \
    --issuer-uri=https://token.actions.githubusercontent.com \
    --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository" \
    --attribute-condition="assertion.repository=='${GITHUB_REPO}'"
gcloud iam service-accounts add-iam-policy-binding "$CI_SA" --role=roles/iam.workloadIdentityUser \
  --member="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github/attribute.repository/${GITHUB_REPO}" >/dev/null

step "Kubernetes secrets (kept out of Git)"
kubectl create namespace workflow --dry-run=client -o yaml | kubectl apply -f -
if ! exists kubectl -n workflow get secret keycloak-db; then
  KC_DB_PASSWORD="$(openssl rand -base64 24 | tr -d '/+=')"
  if gcloud sql users list --instance="$SQL_INSTANCE" --format='value(name)' | grep -qx keycloak; then
    gcloud sql users set-password keycloak --instance="$SQL_INSTANCE" --password="$KC_DB_PASSWORD"
  else
    gcloud sql users create keycloak --instance="$SQL_INSTANCE" --password="$KC_DB_PASSWORD"
  fi
  kubectl -n workflow create secret generic keycloak-db \
    --from-literal=KC_DB_URL_HOST="$DB_IP" \
    --from-literal=KC_DB_USERNAME=keycloak \
    --from-literal=KC_DB_PASSWORD="$KC_DB_PASSWORD"
fi
KC_ADMIN_PASSWORD=""
if ! exists kubectl -n workflow get secret keycloak-admin; then
  KC_ADMIN_PASSWORD="$(openssl rand -base64 18 | tr -d '/+=')"
  kubectl -n workflow create secret generic keycloak-admin \
    --from-literal=KC_BOOTSTRAP_ADMIN_USERNAME=admin \
    --from-literal=KC_BOOTSTRAP_ADMIN_PASSWORD="$KC_ADMIN_PASSWORD"
fi

step "Argo CD"
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -n argocd --server-side --force-conflicts \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl -n argocd rollout status deploy/argocd-server --timeout=300s

cat <<EOF

=====================================================================
 Done. Next steps
=====================================================================
 1. DNS at your sudokey.in provider - add two A records:
      auth.sudokey.in  ->  $LB_IP
      workflow.sudokey.in   ->  $LB_IP

 2. GitHub repo -> Settings -> Secrets and variables -> Actions -> Variables:
      GCP_PROJECT_ID   = $PROJECT_ID
      GCP_WIF_PROVIDER = projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/github/providers/github-oidc
      GCP_SA_EMAIL     = $CI_SA

 3. Push this repo to main (or run the "Build and deploy" workflow by hand).
    It pushes the images and commits the real image names/tags to
    deploy/k8s/kustomization.yaml. Wait for it to finish.

 4. kubectl apply -f deploy/argocd/workflow-app.yaml
EOF
if [[ -n "$KC_ADMIN_PASSWORD" ]]; then
  echo "
 Keycloak admin (https://auth.sudokey.in/admin): admin / $KC_ADMIN_PASSWORD
   -> log in, create a permanent admin user, then delete this one."
fi
echo "
 Argo CD admin password:
   kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
 Argo CD UI:  kubectl -n argocd port-forward svc/argocd-server 8080:443  ->  https://localhost:8080
 Cloud SQL private IP: $DB_IP  (database 'workflow' is ready for the backend)
"
