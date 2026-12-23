#!/usr/bin/env bash
set -euo pipefail

BASE_DIR="/home/ec2-user/repos/EKS_Full/lbc-deploy"
CRD_FILE="${BASE_DIR}/gateway-helm-crd/envoy-gateway-v1.10.1.yaml"
CHART_DIR="${BASE_DIR}/gateway-helm"
VALUES_FILE="${CHART_DIR}/values-prod.yaml"
GATEWAY_CLASS_FILE="${BASE_DIR}/gateway-class/gateway-class.yaml"

RELEASE_NAME="envoy-gateway-custom"
NAMESPACE="envoy-gateway-system"
GATEWAY_CLASS_NAME="envoygatewayclass"

log() {
  printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$*"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "ERROR: required command '$1' not found in PATH" >&2
    exit 1
  }
}

require_file() {
  [[ -f "$1" ]] || {
    echo "ERROR: required file '$1' not found" >&2
    exit 1
  }
}

require_cmd kubectl
require_cmd helm

require_file "$CRD_FILE"
require_file "$VALUES_FILE"
require_file "$GATEWAY_CLASS_FILE"
[[ -d "$CHART_DIR" ]] || {
  echo "ERROR: chart directory '$CHART_DIR' not found" >&2
  exit 1
}

log "Verifying cluster connectivity..."
kubectl cluster-info >/dev/null

log "Step 1/3: Applying Envoy Gateway CRDs via Server-Side Apply..."
kubectl apply --server-side --force-conflicts \
  --field-manager=envoy-gateway-crds \
  -f "$CRD_FILE"

log "Step 2/3: Installing/upgrading Helm release '${RELEASE_NAME}' in '${NAMESPACE}'..."
cd "$BASE_DIR"
helm upgrade --install "$RELEASE_NAME" "$CHART_DIR" \
  -n "$NAMESPACE" \
  --create-namespace \
  -f "$VALUES_FILE" \
  --atomic \
  --wait \
  --timeout 5m

log "Step 3/3: Applying GatewayClass manifest '${GATEWAY_CLASS_FILE}'..."
kubectl apply -f "$GATEWAY_CLASS_FILE"

log "Waiting for controller pods to be Ready..."
kubectl wait --for=condition=Ready pod \
  -n "$NAMESPACE" \
  -l control-plane=envoy-gateway \
  --timeout=180s

log "Verifying GatewayClass status..."
kubectl get gatewayclass -o wide
kubectl wait --for=condition=Accepted "gatewayclass/${GATEWAY_CLASS_NAME}" --timeout=120s || true
kubectl get gatewayclass "$GATEWAY_CLASS_NAME" -o jsonpath='{.status.conditions}'; echo

log "Deployment complete."
