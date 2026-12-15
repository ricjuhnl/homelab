#!/usr/bin/env bash
# ============================================================================
# One-time bootstrap for the talos-homelab GitOps repo.
#
# What it does:
#   1. Installs Argo CD (Helm) with the same chart + values the repo renders.
#   2. Applies the single "root" Application (application-of-applications).
#   3. Argo CD then syncs apps/ and installs every child workload (ESO, Glance,
#      and its own release) — after this, the repo is the source of truth.
#
# Prereqs: kubectl + helm talking to the Talos cluster (KUBECONFIG set).
#
#   export KUBECONFIG=/path/to/talos.kubeconfig
#   ./bootstrap/install-argocd.sh
#
# Retry with this script only until GitOps takes over; use Git after that.
# ============================================================================
set -euo pipefail

# Keep this version in sync with deploy/argocd/kustomization.yaml.
ARGO_CHART_VERSION=10.20.10
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# --- sanity: is the cluster reachable? -------------------------------------
if ! kubectl get nodes >/dev/null 2>&1; then
  echo "ERROR: cannot reach the cluster with the current KUBECONFIG." >&2
  echo "Set KUBECONFIG to a working Talos admin kubeconfig and retry." >&2
  exit 1
fi
echo ">> cluster reachable:"; kubectl get nodes

# --- 1. install/upgrade Argo CD -------------------------------------------
echo ">> installing Argo CD (chart ${ARGO_CHART_VERSION}) into ns argocd"
helm upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm \
  --version "${ARGO_CHART_VERSION}" \
  --namespace argocd --create-namespace \
  --values "${REPO_ROOT}/deploy/argocd/values.yaml" \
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
echo "Bootstrap complete. The root application can sync once repo access is configured."
echo
echo "  UI (LAN):      https://${NODE_IP:-<node-ip>}:30443"
echo "  Admin user:    admin"
echo "  Admin pass:    kubectl -n argocd get secret argocd-initial-admin-secret \\"
echo "                    -o jsonpath='{.data.password}' | base64 -d"
echo "  First login:   change the initial password (stored outside git)."
echo
echo "  Verify:        kubectl -n argocd get applications"
echo "============================================================================"
echo
echo "Next: register the GitHub repo with a read-only token in Settings -> Repositories."
