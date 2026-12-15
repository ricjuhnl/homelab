#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { printf '%s\n' "$*" >&2; exit 1; }
usage='Usage: cilium.sh install | --context ricjuh-talos-homelab {preflight|adopt SHA|upgrade SHA|uninstall --cluster-retired}'
chart=deploy/cilium
if [[ $# == 1 && $1 == install ]]; then
  [[ ! -t 1 ]] || fail 'Redirect the bootstrap bundle to a private file (umask 077): it contains generated TLS keys.'
  # Keep the pin in sync with Kustomize; tests compare the two renders.
  # l2-announcements-interface is not a chart value (chart gap), so it is
  # injected here to stay in sync with the GitOps kustomize patch
  # (deploy/cilium/cilium-config-l2-patch.yaml). Reconcile task t_15a9d5f0.
  helm template cilium cilium --repo https://helm.cilium.io --version 1.18.0 \
    --namespace kube-system --values "$chart/values-talos-homelab.yaml" \
    --set hubble.tls.auto.enabled=true,tls.secretsNamespace.create=true \
    | python3 -c '
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
for d in docs:
    if d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "cilium-config":
        d["data"]["l2-announcements-interface"] = "ens18"
# Append the L2-announcements RBAC so the bootstrap render stays in parity
# with the GitOps kustomize resources entry (single source of truth:
# deploy/cilium/cilium-l2-announcements-rbac.yaml). Reconcile task t_1fb072de.
with open("deploy/cilium/cilium-l2-announcements-rbac.yaml") as f:
    docs += [d for d in yaml.safe_load_all(f) if d]
sys.stdout.write(yaml.safe_dump_all(docs, default_flow_style=False, sort_keys=False))
'
  exit 0
fi

[[ $# -ge 3 && $1 == --context ]] || fail "$usage"
context=$2
[[ $context == ricjuh-talos-homelab ]] || fail 'This script requires the ricjuh-talos-homelab context.'
shift 2
mode=$1
case "$mode" in
  preflight) [[ $# == 1 ]] || fail "$usage" ;;
  adopt|upgrade) [[ $# == 2 && $2 =~ ^[0-9a-f]{40}$ ]] || fail "$usage" ;;
  uninstall) [[ $# == 2 && $2 == --cluster-retired ]] || fail 'Uninstall requires --cluster-retired after evacuating the cluster.' ;;
  *) fail "$usage" ;;
esac

kube() { kubectl --context "$context" --request-timeout=30s "$@"; }
system() { kube -n kube-system "$@"; }
argo() { kube -n argocd "$@"; }
render() { kustomize build --enable-helm "$chart"; }

[[ $(kube config view --minify -o jsonpath='{.contexts[0].context.cluster}') == "$context" ]] || fail 'Kubeconfig cluster does not match the Talos target.'
nodes=$(kube get nodes -o go-template='{{range .items}}{{.status.nodeInfo.osImage}}{{"\n"}}{{end}}')
if [[ -z $nodes ]] || grep -qv '^Talos ' <<< "$nodes"; then
  fail 'Expected only Talos nodes.'
fi

if [[ $mode == uninstall ]]; then
  app=$(argo get application cilium --ignore-not-found -o name)
  [[ -z $app ]] || fail 'Detach Cilium from the root without cascading before uninstall.'
  cordoned=$(kube get nodes -o go-template='{{range .items}}{{if not .spec.unschedulable}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}')
  [[ -z $cordoned ]] || fail 'Every node must be cordoned before uninstall.'
  # The pinned GitOps render excludes Secrets, CRDs and the namespace.
  manifests=$(render)
  if [[ -z $manifests ]] || grep -Eq '^kind: (Secret|Namespace|CustomResourceDefinition|List)$' <<< "$manifests"; then
    fail 'Refusing to delete an empty render or one containing protected resources.'
  fi
  kube delete --ignore-not-found -f - <<< "$manifests"
  exit
fi

kube wait --for=condition=Ready nodes --all --timeout=10s
proxy=$(system get cm -l k8s-app=kube-proxy -o go-template='{{range .items}}{{index .data "config.conf"}}{{end}}')
grep -qx 'mode: nftables' <<< "$proxy" || fail 'Expected Talos-owned kube-proxy in nftables mode.'
[[ $(system get cm cilium-config -o jsonpath='{.data.kube-proxy-replacement}/{.data.ipam}') == false/kubernetes ]] || fail 'Expected Cilium CNI-only with Kubernetes IPAM.'
[[ $(argo get cm argocd-cm -o jsonpath='{.data.application\.resourceTrackingMethod}') == annotation ]] || fail 'Expected Argo CD annotation tracking.'
system get secret cilium-ca hubble-server-certs -o name
for resource in ds/kube-proxy ds/cilium ds/cilium-envoy deployment/cilium-operator; do
  system rollout status "$resource" --timeout=20s
done

if [[ $mode != preflight ]]; then
  revision=$2
  dirty=$(git status --porcelain -- "$chart")
  [[ $(git rev-parse HEAD) == "$revision" && -z $dirty ]] || fail 'Check out the reviewed SHA with an unmodified Cilium chart directory.'
  tracking=$(system get ds cilium -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/tracking-id}')
  if [[ $mode == adopt ]]; then
    [[ -z $tracking ]] || fail 'Cilium is already tracked; use the upgrade workflow.'
  else
    [[ $tracking == cilium:apps/DaemonSet:kube-system/cilium ]] || fail 'Adopt Cilium before attempting an upgrade.'
  fi
fi

manifests=$(render)
[[ -n $manifests ]] || fail 'Refusing to diff an empty render.'
rc=0
unset KUBECTL_EXTERNAL_DIFF
kube diff --server-side --force-conflicts --field-manager=argocd-controller -f - <<< "$manifests" || rc=$?
if [[ $mode == upgrade ]]; then
  (( rc <= 1 )) || fail 'Server-side diff failed; no sync requested.'
else
  (( rc == 0 )) || fail 'Cilium does not have a clean server-side diff; no sync requested.'
fi
[[ $mode != preflight ]] || exit 0

# Compare-and-set: never replace an operation or sync a SHA Argo CD has not compared.
state=$(argo get application cilium -o go-template='{{.metadata.resourceVersion}} {{.status.sync.revision}} {{if .operation}}busy{{else}}idle{{end}}')
read -r rv compared operation <<< "$state"
[[ $rv =~ ^[0-9]+$ && $compared == "$revision" && $operation == idle ]] || fail 'Refresh the Cilium Application and verify the compared revision and operation status.'
# kubectl-created operations do not inherit Application sync options.
argo patch application cilium --type=json -p "[{\"op\":\"test\",\"path\":\"/metadata/resourceVersion\",\"value\":\"$rv\"},{\"op\":\"add\",\"path\":\"/operation\",\"value\":{\"sync\":{\"revision\":\"$revision\",\"prune\":false,\"syncOptions\":[\"ServerSideApply=true\",\"ClientSideApplyMigration=false\",\"FailOnSharedResource=true\",\"Prune=false\"]}}}]"
printf 'Sync requested for %s; verify operation result and Cilium rollout before proceeding.\n' "$revision"
