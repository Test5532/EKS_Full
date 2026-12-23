#!/usr/bin/env bash
set -euo pipefail

BASE_DIR="/home/ec2-user/repos/EKS_Full/lbc-deploy"
LBC_CHART_DIR="${BASE_DIR}/aws-load-balancer-controller"
LBC_VALUES_FILE="${LBC_CHART_DIR}/values-prod.yaml"
LBC_RELEASE_NAME="aws-load-balancer-controller"
LBC_NAMESPACE="kube-system"
LBC_SA_NAME="aws-load-balancer-controller"
LBC_ROLE_PREFIX="demo-eks-lb-controller-irsa-role"

CRD_FILE="${BASE_DIR}/gateway-helm-crd/envoy-gateway-v1.10.1.yaml"
CHART_DIR="${BASE_DIR}/gateway-helm"
VALUES_FILE="${CHART_DIR}/values-prod.yaml"
GATEWAY_CLASS_FILE="${BASE_DIR}/gateway-class/gateway-class.yaml"

RELEASE_NAME="envoy-gateway-custom"
NAMESPACE="envoy-gateway-system"
GATEWAY_CLASS_NAME="envoygatewayclass"
EBS_CSI_ROLE_PREFIX="demo-eks-ebs-csi-irsa-role"
KUBENS_VERSION="${KUBENS_VERSION:-v0.9.5}"
CLUSTER_NAME="${CLUSTER_NAME:-demo-eks}"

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

install_kubens() {
  if command -v kubens >/dev/null 2>&1; then
    log "kubens already installed at $(command -v kubens)."
    return 0
  fi

  require_cmd curl
  require_cmd tar

  local tmp_dir install_dir archive_url
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' RETURN

  archive_url="https://github.com/ahmetb/kubectx/releases/download/${KUBENS_VERSION}/kubens_${KUBENS_VERSION}_linux_x86_64.tar.gz"
  log "Installing kubens ${KUBENS_VERSION}..."
  curl -fsSL "$archive_url" -o "${tmp_dir}/kubens.tar.gz"
  tar -xzf "${tmp_dir}/kubens.tar.gz" -C "$tmp_dir" kubens
  chmod +x "${tmp_dir}/kubens"

  if [[ -w /usr/local/bin ]]; then
    install_dir="/usr/local/bin"
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    sudo mv "${tmp_dir}/kubens" /usr/local/bin/kubens
    log "kubens installed to /usr/local/bin/kubens."
    return 0
  else
    install_dir="${HOME}/.local/bin"
    mkdir -p "$install_dir"
  fi

  mv "${tmp_dir}/kubens" "${install_dir}/kubens"
  log "kubens installed to ${install_dir}/kubens."
}

require_cmd kubectl
require_cmd helm

# Accept AWS Account ID via CLI arg ($1) or interactive prompt.
AWS_ACCOUNT_ID="${1:-}"
if [[ -z "$AWS_ACCOUNT_ID" ]]; then
  read -r -p "Enter 12-digit AWS Account ID: " AWS_ACCOUNT_ID
fi

if [[ ! "$AWS_ACCOUNT_ID" =~ ^[0-9]{12}$ ]]; then
  echo "ERROR: AWS Account ID must be a 12-digit number (got '${AWS_ACCOUNT_ID}')." >&2
  exit 1
fi

EBS_CSI_ROLE_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${EBS_CSI_ROLE_PREFIX}"
LBC_ROLE_ARN="arn:aws:iam::${AWS_ACCOUNT_ID}:role/${LBC_ROLE_PREFIX}"

require_file "$CRD_FILE"
require_file "$VALUES_FILE"
require_file "$GATEWAY_CLASS_FILE"
[[ -d "$CHART_DIR" ]] || {
  echo "ERROR: chart directory '$CHART_DIR' not found" >&2
  exit 1
}
[[ -d "$LBC_CHART_DIR" ]] || {
  echo "ERROR: LBC chart directory '$LBC_CHART_DIR' not found" >&2
  exit 1
}

install_kubens

log "Verifying cluster connectivity..."
kubectl cluster-info >/dev/null

log "Step 0a/4: Annotating ebs-csi-controller-sa with IRSA role ${EBS_CSI_ROLE_ARN}..."
kubectl annotate serviceaccount ebs-csi-controller-sa \
  -n kube-system \
  "eks.amazonaws.com/role-arn=${EBS_CSI_ROLE_ARN}" \
  --overwrite

log "Step 0b/4: Restarting ebs-csi-controller deployment..."
kubectl rollout restart deployment ebs-csi-controller -n kube-system
kubectl rollout status deployment ebs-csi-controller -n kube-system --timeout=180s

log "Step 0c/4: Applying gp3 StorageClass (ebs-sc-gp3)..."
cat <<EOF | kubectl apply -f -
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ebs-sc-gp3
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: ebs.csi.aws.com
reclaimPolicy: Retain
volumeBindingMode: WaitForFirstConsumer
parameters:
  type: gp3
EOF

log "Step 1a/4: Installing/upgrading AWS Load Balancer Controller from '${LBC_CHART_DIR}'..."
LBC_HELM_ARGS=(
  -n "$LBC_NAMESPACE"
  --set "clusterName=${CLUSTER_NAME}"
  --set "serviceAccount.name=${LBC_SA_NAME}"
  --atomic
  --wait
  --timeout 5m
)
if [[ -f "$LBC_VALUES_FILE" ]]; then
  LBC_HELM_ARGS=(-f "$LBC_VALUES_FILE" "${LBC_HELM_ARGS[@]}")
fi
helm upgrade --install "$LBC_RELEASE_NAME" "$LBC_CHART_DIR" "${LBC_HELM_ARGS[@]}"

log "Step 1b/4: Annotating ${LBC_SA_NAME} with IRSA role ${LBC_ROLE_ARN}..."
kubectl annotate serviceaccount "$LBC_SA_NAME" \
  -n "$LBC_NAMESPACE" \
  "eks.amazonaws.com/role-arn=${LBC_ROLE_ARN}" \
  --overwrite

log "Step 1c/4: Restarting ${LBC_RELEASE_NAME} deployment..."
kubectl rollout restart deployment "$LBC_RELEASE_NAME" -n "$LBC_NAMESPACE"
kubectl rollout status deployment "$LBC_RELEASE_NAME" -n "$LBC_NAMESPACE" --timeout=180s

log "Step 2/4: Applying Envoy Gateway CRDs via Server-Side Apply..."
kubectl apply --server-side --force-conflicts \
  --field-manager=envoy-gateway-crds \
  -f "$CRD_FILE"

log "Step 3/4: Installing/upgrading Helm release '${RELEASE_NAME}' in '${NAMESPACE}'..."
cd "$BASE_DIR"
helm upgrade --install "$RELEASE_NAME" "$CHART_DIR" \
  -n "$NAMESPACE" \
  --create-namespace \
  -f "$VALUES_FILE" \
  --atomic \
  --wait \
  --timeout 5m

log "Step 4/4: Applying GatewayClass manifest '${GATEWAY_CLASS_FILE}'..."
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
