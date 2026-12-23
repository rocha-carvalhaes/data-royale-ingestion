#!/usr/bin/env bash
# Cria (ou confere) a infraestrutura do warehouse no GCP (issue #17). Pode rodar de novo sem problema.
#
# Uso:  bash infra/warehouse_gcp.sh [projeto] [regiao]
#
# O que faz:
#   1. ativa a API sts (necessária para o Workload Identity Federation);
#   2. cria o bucket PRIVADO das camadas silver e gold (acesso uniforme, acesso público proibido, sem
#      mudança de classe de armazenamento: o ciclo de vida do bronze não se aplica aqui);
#   3. cria a conta de serviço do GitHub Actions, sem nenhum papel no projeto:
#        - objectViewer no bronze (só lê; o bronze continua write-once);
#        - objectAdmin no bucket novo (o dbt sobrescreve e apaga);
#   4. cria o pool e o provedor OIDC do GitHub e deixa SÓ o repositório do warehouse, na branch main,
#      assumir a conta (sem chave JSON). A condição confere o id do repositório e do dono, para um
#      repositório renomeado ou recriado com o mesmo nome não herdar o acesso.
# Não mexe no bronze (além do papel de leitura), no bucket público nem na VM.
set -euo pipefail

PROJETO=${1:-clash-royale-ingestion}
REGIAO=${2:-us-central1}

BRONZE=clash-royale-raw-battlelog
BUCKET=data-royale-warehouse
CONTA=data-royale-warehouse-ci
POOL=github-actions
PROVEDOR=data-royale-warehouse
REPO=rocha-carvalhaes/data-royale-warehouse
REPO_ID=1508725658      # gh api repos/$REPO -q .id
DONO_ID=140097569       # gh api repos/$REPO -q .owner.id
EMAIL="${CONTA}@${PROJETO}.iam.gserviceaccount.com"
NUMERO=$(gcloud projects describe "${PROJETO}" --format='value(projectNumber)')

gcloud services enable sts.googleapis.com --project "${PROJETO}"

if ! gcloud storage buckets describe "gs://${BUCKET}" --project "${PROJETO}" >/dev/null 2>&1; then
  gcloud storage buckets create "gs://${BUCKET}" --project "${PROJETO}" --location "${REGIAO}" \
    --uniform-bucket-level-access --public-access-prevention --default-storage-class=STANDARD
else
  echo "o bucket gs://${BUCKET} já existe; só confiro a configuração"
fi

if ! gcloud iam service-accounts describe "${EMAIL}" --project "${PROJETO}" >/dev/null 2>&1; then
  gcloud iam service-accounts create "${CONTA}" --project "${PROJETO}" \
    --display-name "Warehouse (GitHub Actions)" \
    --description "dbt no GitHub Actions: lê o bronze e grava silver e gold; sem papel no projeto"
fi

gcloud storage buckets add-iam-policy-binding "gs://${BRONZE}" --member "serviceAccount:${EMAIL}" \
  --role roles/storage.objectViewer >/dev/null
gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" --member "serviceAccount:${EMAIL}" \
  --role roles/storage.objectAdmin >/dev/null

if ! gcloud iam workload-identity-pools describe "${POOL}" --location global --project "${PROJETO}" >/dev/null 2>&1; then
  gcloud iam workload-identity-pools create "${POOL}" --location global --project "${PROJETO}" \
    --display-name "GitHub Actions"
fi

if ! gcloud iam workload-identity-pools providers describe "${PROVEDOR}" --workload-identity-pool "${POOL}" \
     --location global --project "${PROJETO}" >/dev/null 2>&1; then
  gcloud iam workload-identity-pools providers create-oidc "${PROVEDOR}" --workload-identity-pool "${POOL}" \
    --location global --project "${PROJETO}" --display-name "data-royale-warehouse" \
    --issuer-uri "https://token.actions.githubusercontent.com" \
    --attribute-mapping "google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.ref=assertion.ref" \
    --attribute-condition "assertion.repository_id == '${REPO_ID}' && assertion.repository_owner_id == '${DONO_ID}' && assertion.ref == 'refs/heads/main'"
fi

gcloud iam service-accounts add-iam-policy-binding "${EMAIL}" --project "${PROJETO}" \
  --role roles/iam.workloadIdentityUser \
  --member "principalSet://iam.googleapis.com/projects/${NUMERO}/locations/global/workloadIdentityPools/${POOL}/attribute.repository/${REPO}" >/dev/null

echo
echo "Pronto. Para o workflow do Actions (google-github-actions/auth):"
echo "  workload_identity_provider: projects/${NUMERO}/locations/global/workloadIdentityPools/${POOL}/providers/${PROVEDOR}"
echo "  service_account:            ${EMAIL}"
echo "Conferência:"
gcloud storage buckets describe "gs://${BUCKET}" --format='value(location,uniform_bucket_level_access,public_access_prevention)'
gcloud storage buckets get-iam-policy "gs://${BUCKET}" --format='value(bindings.role,bindings.members)'
