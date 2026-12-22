#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

NAMESPACE="${NAMESPACE:-mediamesh}"
WAIT="false"
SERVICE=""
TAG=""

list_services() {
  local svc_dir
  for svc_dir in "$REPO_ROOT/services"/*/; do
    [[ -f "${svc_dir}values.yaml" ]] && basename "$svc_dir"
  done | tr '\n' ' '
}

usage() {
  cat <<EOF
Usage: $0 [options] <service> [image-tag]

Deploy or upgrade a single MediaMesh microservice using Helm.
Available services: $(list_services)

Options:
  --namespace <ns>    Target namespace (default: $NAMESPACE)
  --wait              Wait for deployment rollout to complete
  -h, --help          Show this help message and exit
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

POSITIONAL=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --namespace)
      require_value "$1" "$#" "${2:-}"
      NAMESPACE="$2"
      shift 2
      ;;
    --wait)
      WAIT="true"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

if [[ "${#POSITIONAL[@]}" -lt 1 ]]; then
  echo "ERROR: Missing required <service> argument." >&2
  usage >&2
  exit 1
fi

SERVICE="${POSITIONAL[0]}"
TAG="${POSITIONAL[1]:-}"

CHART_PATH="$REPO_ROOT/charts/mediamesh-service"
VALUES_FILE="$REPO_ROOT/services/$SERVICE/values.yaml"

if [[ ! -f "$VALUES_FILE" ]]; then
  echo "ERROR: Unknown service '$SERVICE' (values file not found: $VALUES_FILE)." >&2
  echo "Available services: $(list_services)" >&2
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

CURRENT_CONTEXT="$(kubectl config current-context 2>/dev/null || true)"
if [[ -z "$CURRENT_CONTEXT" ]]; then
  echo "ERROR: No active kubectl context found. Configure kubeconfig before running this script." >&2
  exit 1
fi

HELM_ARGS=(
  upgrade --install "$SERVICE" "$CHART_PATH"
  --namespace "$NAMESPACE"
  --create-namespace
  -f "$VALUES_FILE"
)

if [[ -n "$TAG" ]]; then
  HELM_ARGS+=(--set-string "image.tag=$TAG")
fi

if [[ "$WAIT" == "true" ]]; then
  HELM_ARGS+=(--wait --timeout 5m)
fi

echo "==> Deploying ${SERVICE} to namespace '${NAMESPACE}' (context: ${CURRENT_CONTEXT})..."
helm "${HELM_ARGS[@]}"
