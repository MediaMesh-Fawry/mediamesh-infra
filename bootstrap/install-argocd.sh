#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ARGOCD_NS="${ARGOCD_NS:-argocd}"
ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-}"
REPO_URL="${REPO_URL:-https://github.com/MediaMesh-Fawry/mediamesh-infra.git}"
GITHUB_APP_ID="${GITHUB_APP_ID:-}"
GITHUB_APP_INSTALLATION_ID="${GITHUB_APP_INSTALLATION_ID:-}"
GITHUB_APP_PRIVATE_KEY_FILE="${GITHUB_APP_PRIVATE_KEY_FILE:-}"

usage() {
  cat <<EOF
Usage: $0 [options]

Install Argo CD into the current kubectl context, register the GitOps repository,
and apply all Argo CD Applications and ApplicationSets from argocd/.

Options:
  --app-id <id>                GitHub App ID
  --installation-id <id>       Numeric GitHub App Installation ID (not its settings URL)
  --private-key-file <path>    Path to GitHub App private key (.pem)
  --repo-url <url>             GitOps repository URL (default: $REPO_URL)
  --namespace <ns>             Argo CD namespace (default: $ARGOCD_NS)
  --chart-version <version>    Pin argo/argo-cd Helm chart version (optional)
  -h, --help                   Show this help message and exit

Environment variables:
  ARGOCD_NS, ARGOCD_CHART_VERSION, REPO_URL,
  GITHUB_APP_ID, GITHUB_APP_INSTALLATION_ID, GITHUB_APP_PRIVATE_KEY_FILE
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
    --app-id)
      require_value "$1" "$#" "${2:-}"
      GITHUB_APP_ID="$2"
      shift 2
      ;;
    --installation-id)
      require_value "$1" "$#" "${2:-}"
      GITHUB_APP_INSTALLATION_ID="$2"
      shift 2
      ;;
    --private-key-file)
      require_value "$1" "$#" "${2:-}"
      GITHUB_APP_PRIVATE_KEY_FILE="$2"
      shift 2
      ;;
    --repo-url)
      require_value "$1" "$#" "${2:-}"
      REPO_URL="$2"
      shift 2
      ;;
    --namespace)
      require_value "$1" "$#" "${2:-}"
      ARGOCD_NS="$2"
      shift 2
      ;;
    --chart-version)
      require_value "$1" "$#" "${2:-}"
      ARGOCD_CHART_VERSION="$2"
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

# Validate GitHub App credentials before touching the cluster
HAS_APP_ANY="false"
HAS_APP_ALL="false"
if [[ -n "$GITHUB_APP_ID" || -n "$GITHUB_APP_INSTALLATION_ID" || -n "$GITHUB_APP_PRIVATE_KEY_FILE" ]]; then
  HAS_APP_ANY="true"
  if [[ -n "$GITHUB_APP_ID" && -n "$GITHUB_APP_INSTALLATION_ID" && -n "$GITHUB_APP_PRIVATE_KEY_FILE" ]]; then
    HAS_APP_ALL="true"
  fi
fi

if [[ "$HAS_APP_ANY" == "true" && "$HAS_APP_ALL" != "true" ]]; then
  echo "ERROR: Incomplete GitHub App credentials. Provide all three: --app-id, --installation-id, and --private-key-file." >&2
  exit 1
fi

if [[ "$HAS_APP_ALL" == "true" && ! "$GITHUB_APP_INSTALLATION_ID" =~ ^[0-9]+$ ]]; then
  echo "ERROR: GitHub App Installation ID must be numeric (for example, use the number from the installation URL, not the URL itself)." >&2
  exit 1
fi

if [[ "$HAS_APP_ALL" == "true" && ! -r "$GITHUB_APP_PRIVATE_KEY_FILE" ]]; then
  echo "ERROR: Private key file not found or not readable: $GITHUB_APP_PRIVATE_KEY_FILE" >&2
  exit 1
fi

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "ERROR: Required command '$1' is not installed or not in PATH." >&2
    exit 1
  fi
}

require_cmd kubectl
require_cmd helm
require_cmd base64

CURRENT_CONTEXT="$(kubectl config current-context 2>/dev/null || true)"
if [[ -z "$CURRENT_CONTEXT" ]]; then
  echo "ERROR: No active kubectl context found. Configure kubeconfig before running this script." >&2
  exit 1
fi
echo "==> Using Kubernetes context: ${CURRENT_CONTEXT}"

echo "==> 1. Ensuring namespace '${ARGOCD_NS}' exists..."
kubectl create namespace "$ARGOCD_NS" --dry-run=client -o yaml | kubectl apply -f -

echo "==> 2. Adding and updating Argo Helm repository..."
helm repo add argo https://argoproj.github.io/argo-helm --force-update
helm repo update argo

echo "==> 3. Installing Argo CD via Helm..."
HELM_ARGS=(
  upgrade --install argocd argo/argo-cd
  --namespace "$ARGOCD_NS"
  -f "$REPO_ROOT/argocd/values/argocd.yaml"
)
if [[ -n "$ARGOCD_CHART_VERSION" ]]; then
  HELM_ARGS+=(--version "$ARGOCD_CHART_VERSION")
fi
helm "${HELM_ARGS[@]}"

echo "==> 4. Waiting for Argo CD CRDs and components..."
kubectl wait --for=condition=Established crd/applications.argoproj.io crd/applicationsets.argoproj.io --timeout=120s
kubectl rollout status statefulset/argocd-application-controller -n "$ARGOCD_NS" --timeout=180s
kubectl rollout status deployment/argocd-server -n "$ARGOCD_NS" --timeout=180s
kubectl rollout status deployment/argocd-repo-server -n "$ARGOCD_NS" --timeout=180s
kubectl rollout status deployment/argocd-applicationset-controller -n "$ARGOCD_NS" --timeout=180s

if [[ "$HAS_APP_ALL" == "true" ]]; then
  echo "==> 5. Registering GitOps repo credentials in Argo CD via GitHub App..."
  kubectl create secret generic mediamesh-infra-repo \
    -n "$ARGOCD_NS" \
    --from-literal=type="git" \
    --from-literal=url="$REPO_URL" \
    --from-literal=githubAppID="$GITHUB_APP_ID" \
    --from-literal=githubAppInstallationID="$GITHUB_APP_INSTALLATION_ID" \
    --from-file=githubAppPrivateKey="$GITHUB_APP_PRIVATE_KEY_FILE" \
    --dry-run=client -o yaml | kubectl apply -f -
  kubectl label secret mediamesh-infra-repo \
    -n "$ARGOCD_NS" \
    argocd.argoproj.io/secret-type=repository \
    --overwrite
else
  echo "WARNING: Skipping repo credentials secret. If '${REPO_URL}' is private, re-run with --app-id, --installation-id, and --private-key-file." >&2
fi

echo "==> 6. Applying Argo CD Applications & ApplicationSet..."
kubectl apply -k "$REPO_ROOT/argocd"

ADMIN_PASS="$(kubectl get secret argocd-initial-admin-secret -n "$ARGOCD_NS" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true)"

cat <<EOF

Argo CD installed and syncing!
  Context:  ${CURRENT_CONTEXT}
  UI:       kubectl port-forward --address 0.0.0.0 svc/argocd-server -n ${ARGOCD_NS} 8088:80
  URL:      http://<host>:8088  (http://localhost:8088 locally)
  User:     admin
  Password: ${ADMIN_PASS:-<check argocd-initial-admin-secret>}
EOF
