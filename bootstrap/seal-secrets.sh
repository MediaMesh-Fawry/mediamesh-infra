#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ENV_FILE="${ENV_FILE:-$REPO_ROOT/secrets/.env.local}"
SEALED_DIR="$REPO_ROOT/secrets/sealed"
KUSTOMIZATION_FILE="$REPO_ROOT/secrets/kustomization.yaml"
NAMESPACE="${NAMESPACE:-mediamesh}"
CERT_FILE=""

usage() {
  cat <<EOF
Usage: $0 [options]

Seal MediaMesh Kubernetes secrets into secrets/sealed/*.yaml using kubeseal
and regenerate secrets/kustomization.yaml so Argo CD can sync them.

Options:
  --env-file <path>   Path to plaintext .env file (default: secrets/.env.local)
  --cert <path>       Optional kubeseal public cert file (offline sealing)
  --namespace <ns>    Target namespace for secrets (default: $NAMESPACE)
  -h, --help          Show this help message and exit
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file)
      ENV_FILE="${2:-}"
      shift 2
      ;;
    --cert)
      CERT_FILE="${2:-}"
      shift 2
      ;;
    --namespace)
      NAMESPACE="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "ERROR: Required command '$1' is not installed or not in PATH." >&2
    exit 1
  fi
}

require_cmd kubectl
require_cmd kubeseal

if [[ ! -f "$ENV_FILE" ]]; then
  echo "ERROR: Env file not found: $ENV_FILE" >&2
  echo "Create it first: cp secrets/.env.example secrets/.env.local" >&2
  exit 1
fi

# Load variables from ENV_FILE safely
set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

KUBESEAL_ARGS=(--format yaml)
if [[ -n "$CERT_FILE" ]]; then
  KUBESEAL_ARGS+=(--cert "$CERT_FILE")
fi

mkdir -p "$SEALED_DIR"

seal_generic() {
  local name="$1"
  shift
  local out="$SEALED_DIR/${name}.yaml"
  echo "==> Sealing ${name} -> secrets/sealed/${name}.yaml"
  kubectl create secret generic "$name" \
    -n "$NAMESPACE" \
    "$@" \
    --dry-run=client -o yaml \
  | kubeseal "${KUBESEAL_ARGS[@]}" > "$out"
}

# 1. Core infra secrets
seal_generic postgres-secrets \
  --from-literal="POSTGRES_USER=${POSTGRES_USER}" \
  --from-literal="POSTGRES_PASSWORD=${POSTGRES_PASSWORD}" \
  --from-literal="POSTGRES_DB=${POSTGRES_DB}" \
  --from-literal="IDENTITY_DB_PASSWORD=${IDENTITY_DB_PASSWORD}" \
  --from-literal="PAYMENT_DB_PASSWORD=${PAYMENT_DB_PASSWORD}" \
  --from-literal="LIBRARY_DB_PASSWORD=${LIBRARY_DB_PASSWORD}" \
  --from-literal="INGESTION_DB_PASSWORD=${INGESTION_DB_PASSWORD}" \
  --from-literal="TRANSCODING_DB_PASSWORD=${TRANSCODING_DB_PASSWORD}" \
  --from-literal="STREAMING_DB_PASSWORD=${STREAMING_DB_PASSWORD}"

seal_generic rabbitmq-secrets \
  --from-literal="RABBITMQ_DEFAULT_USER=${RABBITMQ_DEFAULT_USER}" \
  --from-literal="RABBITMQ_DEFAULT_PASS=${RABBITMQ_DEFAULT_PASS}"

seal_generic rustfs-secrets \
  --from-literal="RUSTFS_ACCESS_KEY=${RUSTFS_ACCESS_KEY}" \
  --from-literal="RUSTFS_SECRET_KEY=${RUSTFS_SECRET_KEY}"

# 2. Shared microservice secrets (mounted by all services that need RabbitMQ / RustFS / Redis)
seal_generic shared-service-secrets \
  --from-literal="REDIS_PASSWORD=${REDIS_PASSWORD:-}" \
  --from-literal="RABBITMQ_ADDRESSES=amqp://${RABBITMQ_DEFAULT_USER}:${RABBITMQ_DEFAULT_PASS}@rabbitmq.${NAMESPACE}.svc.cluster.local:5672" \
  --from-literal="STORAGE_ACCESS_KEY=${RUSTFS_ACCESS_KEY}" \
  --from-literal="STORAGE_SECRET_KEY=${RUSTFS_SECRET_KEY}"

# 3. Per-service secrets (only keys unique to each service)
seal_generic identity-secrets    --from-literal="DB_PASSWORD=${IDENTITY_DB_PASSWORD}"
seal_generic library-secrets     --from-literal="DB_PASSWORD=${LIBRARY_DB_PASSWORD}"
seal_generic ingestion-secrets   --from-literal="DB_PASSWORD=${INGESTION_DB_PASSWORD}"
seal_generic transcoding-secrets --from-literal="DB_PASSWORD=${TRANSCODING_DB_PASSWORD}"
seal_generic streaming-secrets   --from-literal="DB_PASSWORD=${STREAMING_DB_PASSWORD}"

# 4. Optional private GHCR pull secret
if [[ -n "${GHCR_TOKEN:-}" ]]; then
  echo "==> Sealing ghcr-secret -> secrets/sealed/ghcr-secret.yaml"
  kubectl create secret docker-registry ghcr-secret \
    -n "$NAMESPACE" \
    --docker-server=ghcr.io \
    --docker-username="${GHCR_USER:-mediamesh}" \
    --docker-password="${GHCR_TOKEN}" \
    --dry-run=client -o yaml \
  | kubeseal "${KUBESEAL_ARGS[@]}" > "$SEALED_DIR/ghcr-secret.yaml"
fi

# 5. Regenerate secrets/kustomization.yaml
echo "==> Updating secrets/kustomization.yaml..."
{
  echo "apiVersion: kustomize.config.k8s.io/v1beta1"
  echo "kind: Kustomization"
  echo ""
  echo "resources:"
  for f in "$SEALED_DIR"/*.yaml; do
    [[ -f "$f" ]] || continue
    echo "  - sealed/$(basename "$f")"
  done
} > "$KUSTOMIZATION_FILE"

cat <<'EOF'

Done! Sealed secrets written to secrets/sealed/ and listed in secrets/kustomization.yaml.
Next steps:
  1. Commit and push secrets/ so Argo CD syncs them:
       git add secrets/kustomization.yaml secrets/sealed/
       git commit -m "chore(secrets): update sealed secrets"
       git push
  2. Or apply immediately without waiting for Argo CD:
       kubectl apply -k secrets/
EOF
