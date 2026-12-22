#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

CPUS="${CPUS:-4}"
MEMORY_MB="${MEMORY_MB:-8192}"
MINIKUBE_DRIVER="${MINIKUBE_DRIVER:-docker}"
SKIP_MINIKUBE="${SKIP_MINIKUBE:-false}"

usage() {
  cat <<EOF
Usage: $0 [options]

Bootstrap the MediaMesh cluster imperatively (without Argo CD):
  1. Optionally start Minikube and enable ingress + metrics-server
  2. Create mediamesh namespace
  3. Install Bitnami Sealed Secrets controller
  4. Apply sealed secrets from secrets/ (if present)
  5. Install core infrastructure chart (Postgres, Redis, RabbitMQ, RustFS)

Options:
  --cpus <n>                   Minikube CPU count (default: $CPUS)
  --memory <mb>                Minikube memory in MB (default: $MEMORY_MB)
  --driver <driver>            Minikube driver (default: $MINIKUBE_DRIVER)
  --skip-minikube              Use the current kubectl context instead of starting Minikube
  -h, --help                   Show this help message and exit
EOF
}

require_value() {
  local flag="$1"
  local remaining="$2"
  local value="${3:-}"
  if [[ "$remaining" -lt 2 || -z "$value" ]]; then
    echo "ERROR: Option '$flag' requires a non-empty value." >&2
    usage >&2
    exit 1
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cpus)
      require_value "$1" "$#" "${2:-}"
      CPUS="$2"
      shift 2
      ;;
    --memory)
      require_value "$1" "$#" "${2:-}"
      MEMORY_MB="$2"
      shift 2
      ;;
    --driver)
      require_value "$1" "$#" "${2:-}"
      MINIKUBE_DRIVER="$2"
      shift 2
      ;;
    --skip-minikube)
      SKIP_MINIKUBE="true"
      shift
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
require_cmd helm

if [[ "$SKIP_MINIKUBE" == "true" ]]; then
  CURRENT_CONTEXT="$(kubectl config current-context 2>/dev/null || true)"
  if [[ -z "$CURRENT_CONTEXT" ]]; then
    echo "ERROR: No active kubectl context found. Configure kubeconfig before using --skip-minikube." >&2
    exit 1
  fi
  echo "==> 1. Skipping Minikube startup (--skip-minikube set); using context: ${CURRENT_CONTEXT}"
else
  require_cmd minikube
  echo "==> 1. Starting Minikube (driver=${MINIKUBE_DRIVER}, cpus=${CPUS}, memory=${MEMORY_MB}MB)..."
  HOST_STATUS="$(minikube status --format='{{.Host}}' 2>/dev/null || true)"
  if [[ "$HOST_STATUS" != "Running" ]]; then
    MINIKUBE_ARGS=(start --driver="$MINIKUBE_DRIVER" --cpus="$CPUS" --memory="$MEMORY_MB")
    if [[ "${EUID:-$(id -u)}" -eq 0 && "$MINIKUBE_DRIVER" == "docker" ]]; then
      MINIKUBE_ARGS+=(--force)
    fi
    minikube "${MINIKUBE_ARGS[@]}"
  else
    echo "Minikube is already running."
  fi

  echo "==> 2. Enabling Minikube addons (ingress, metrics-server)..."
  minikube addons enable ingress
  minikube addons enable metrics-server
fi

echo "==> 3. Creating mediamesh namespace..."
kubectl create namespace mediamesh --dry-run=client -o yaml | kubectl apply -f -

echo "==> 4. Installing Sealed Secrets controller..."
helm repo add sealed-secrets https://bitnami-labs.github.io/sealed-secrets --force-update
helm repo update sealed-secrets
helm upgrade --install sealed-secrets sealed-secrets/sealed-secrets \
  --namespace kube-system \
  -f "$REPO_ROOT/secrets/values/sealed-secrets.yaml"
kubectl rollout status deployment/sealed-secrets-controller -n kube-system --timeout=120s

if compgen -G "$REPO_ROOT/secrets/sealed/*.yaml" >/dev/null; then
  echo "==> 5. Applying sealed secrets..."
  kubectl apply -k "$REPO_ROOT/secrets"
else
  echo "==> 5. No sealed secrets found in secrets/sealed/."
  echo "    Run: cp secrets/.env.example secrets/.env.local && ./bootstrap/seal-secrets.sh && kubectl apply -k secrets/"
fi

echo "==> 6. Installing core infrastructure via Helm (Postgres, Redis, RabbitMQ, RustFS)..."
helm upgrade --install mediamesh-infra "$REPO_ROOT/infra" \
  --namespace mediamesh \
  --create-namespace

echo "==> 7. Waiting for core infra StatefulSets to become ready..."
kubectl rollout status statefulset/postgres -n mediamesh --timeout=180s
kubectl rollout status statefulset/redis -n mediamesh --timeout=120s
kubectl rollout status statefulset/rabbitmq -n mediamesh --timeout=180s
kubectl rollout status statefulset/rustfs -n mediamesh --timeout=180s

cat <<'EOF'

Cluster is up! Next steps:
  Seal secrets (if not done): ./bootstrap/seal-secrets.sh && kubectl apply -k secrets/
  Deploy a service:           ./bootstrap/deploy-service.sh ingestion
  RabbitMQ UI:                kubectl port-forward --address 0.0.0.0 svc/rabbitmq -n mediamesh 15672:15672
  RustFS S3 / UI:             kubectl port-forward --address 0.0.0.0 svc/rustfs -n mediamesh 9000:9000 9001:9001
EOF
