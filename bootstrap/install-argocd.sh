#!/usr/bin/env bash
# ============================================================================
# One-time bootstrap for the talos-homelab GitOps repo.
#
# What it does:
#   1. Installs Argo CD (Helm) — the SAME chart + values the repo manages, so
#      the "argocd" Application in apps/ adopts this exact release.
#   2. Applies the single "root" Application (application-of-applications).
#   3. Argo CD then syncs apps/ and installs every child workload (ESO, Glance,
#      and its own release) — after this, the repo is the source of truth.
#
# Prereqs: kubectl + helm talking to the Talos cluster (KUBECONFIG set).
#
#   export KUBECONFIG=/path/to/talos.kubeconfig
#   ./bootstrap/install-argocd.sh
#
# Idempotent: safe to re-run (helm upgrade --install + kubectl apply).
# ============================================================================
set -euo pipefail

ARGO_CHART_VERSION="${ARGO_CHART_VERSION:-10.20.10}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# --- sanity: is the cluster reachable? -------------------------------------
if ! kubectl get nodes >/dev/null 2>&1; then
  echo "ERROR: cannot reach the cluster with the current KUBECONFIG." >&2
  echo "Set KUBECONFIG to a working Talos admin kubeconfig and retry." >&2
  exit 1
fi
echo ">> cluster reachable:"; kubectl get nodes

# --- 1. install/upgrade Argo CD (values mirror apps/argocd.yaml) -----------
helm repo add argo https://argoproj.github.io/argo-helm >/dev/null 2>&1 || true
helm repo update >/dev/null 2>&1 || true

echo ">> installing Argo CD (chart ${ARGO_CHART_VERSION}) into ns argocd"
helm upgrade --install argocd argo/argo-cd \
  --version "${ARGO_CHART_VERSION}" \
  --namespace argocd --create-namespace \
  --set global.domain=talos.local \
  --set server.ingress.enabled=false \
  --set server.service.type=NodePort \
  --set server.service.nodePortHttp=30080 \
  --wait --timeout 10m

echo ">> waiting for argocd-server to be ready"
kubectl -n argocd rollout status deploy/argocd-server --timeout 300s

# --- 2. create the root Application (app-of-apps entrypoint) ---------------
echo ">> applying root Application"
kubectl apply -f "${REPO_ROOT}/bootstrap/root-app.yaml"

# --- 3. done ----------------------------------------------------------------
NODE_IP="$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' | awk '{print $1}')"
echo
echo "============================================================================"
echo "Bootstrap complete. Argo CD is now GitOps-managed from this repo."
echo
echo "  UI:            http://${NODE_IP:-<node-ip>}:30080"
echo "  Admin user:    admin"
echo "  Admin pass:    kubectl -n argocd get secret argocd-admin-password \\"
echo "                    -o jsonpath='{.data.password}' | base64 -d"
echo "  First login:   set a new password when prompted (stored outside git)."
echo
echo "  Verify:        kubectl -n argocd get applications"
echo "============================================================================"
echo
echo "Next: give Argo CD read access to the GitHub repo (a PAT), e.g.:"
echo "  argocd repo add https://github.com/ricjuhnl/homelab.git \\"
echo "    --username ricjuhnl --password \"<PAT>\" --name github-homelab"
echo "(or add the repo/creds in the Argo CD UI: Settings -> Repositories)."
