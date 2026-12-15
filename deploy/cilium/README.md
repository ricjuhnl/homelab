# Cilium on `talos-homelab`

This directory pins the existing Cilium 1.18.0 install. `values-talos-homelab.yaml`
keeps Cilium in CNI-only mode with Kubernetes IPAM (pod CIDR `10.244.0.0/16`),
Talos-managed kube-proxy in nftables mode (service CIDR `10.96.0.0/12`),
Talos-managed cgroups, and no `SYS_MODULE` capability. Do not apply these values
to the k3s cluster. Argo CD does not own the Talos bootstrap, Hubble TLS
Secrets, or the `cilium-secrets` namespace.

## Bootstrap a new Omni cluster

Omni remains the first-boot installer. On the machine where you assemble the
Omni template, run this from the repo root:

```bash
bundle_dir=$(mktemp -d)
(umask 077; ./bootstrap/cilium.sh install > "$bundle_dir/cilium.yaml")
```

The script renders an Omni bundle; it does not contact or install into an
existing cluster. The bundle includes freshly generated TLS private keys. Keep
it outside Git and logs. In the **new** cluster's Omni template, use
`kubernetes.manifests` with `name: cilium`, `mode: one-time` and `file:` pointing
at the private bundle relative to the template. In `kubernetes.patches`, keep
the patch that deletes Talos's built-in `KubeFlannelCNIConfig` (`apiVersion:
v1alpha1`, `kind: KubeFlannelCNIConfig`, `$patch: delete`). Leave kube-proxy on.
Use Omni to sync the template before provisioning the nodes. Do not rerun or
apply this bundle to adopt a running cluster: it would replace live TLS keys.

## Adopt the running cluster

1. Run the preflight with the Talos kubeconfig. All health checks and the
   server-side diff must pass. The Envoy JSON render strips the trailing LF
   because the Omni-installed ConfigMap already lacks it.
   ```bash
   export KUBECONFIG=/path/to/talos-homelab-kubeconfig.yaml
   ./bootstrap/cilium.sh --context ricjuh-talos-homelab preflight
   ```
2. After merge, let the root app create `cilium` without syncing its workloads.
   Refresh `cilium` in Argo CD, confirm the SHA on `main`, and inspect the Argo
   diff. Stop if anything is missing or would change beyond Argo tracking
   metadata. The child Application deliberately has no automated sync, pruning,
   or cascade finalizer. Do not enable them for adoption.
3. Check out the reviewed SHA and, from an account that can request syncs by
   patching the child Application in Kubernetes, run:
   ```bash
   ./bootstrap/cilium.sh --context ricjuh-talos-homelab adopt "$(git rev-parse HEAD)"
   ```
   This requests a single non-pruning Argo operation after a clean SSA diff.
   Confirm the operation succeeded and is Synced/Healthy at that SHA. Verify
   agents and operator are still ready, pod networking and DNS work, and the
   Argo CD / Glance LAN NodePorts still respond. An accepted request is not a
   successful sync.

## Upgrade and rollback

Review the Cilium upgrade notes, test in staging, and keep the chart version in
`kustomization.yaml` and the bootstrap script in lockstep. Run
`bash tests/cilium.sh` (Python with PyYAML, Kustomize 5.8.3, Helm 4.3.3) and review the
full Argo diff after merge. If the upgrade requires deleting obsolete objects
or applying CRD migrations, plan those explicitly; this script never prunes.
At the approved, refreshed revision, during the maintenance window:

```bash
./bootstrap/cilium.sh --context ricjuh-talos-homelab upgrade "$(git rev-parse HEAD)"
```

Check the sync result and repeat the networking checks. For rollback, revert
Git to the last validated chart and values, refresh Argo CD and review the
revert diff before requesting the same non-pruning sync. If the CNI or Argo CD
is unhealthy and the normal health gate prevents a sync, use direct Talos/API
access and the last known-good GitOps render as an emergency recovery path;
never reuse the bootstrap bundle on live nodes. Fix the source in Git before
resuming reconciliation.

## Detach or decommission

For an ownership rollback, remove `cilium.yaml` from the root kustomization and
let root remove the **Application only**. Make sure the live Application has no
resources finalizer before removal. Leave the Cilium resources running; do not
run uninstall just to detach the app.

For **cluster decommission only**, first evacuate workloads, cordon every node,
detach the app without cascade, and make sure Omni will not re-install Cilium.
With console/API access independent of pod networking and the last installed
revision checked out, run:

```bash
./bootstrap/cilium.sh --context ricjuh-talos-homelab uninstall --cluster-retired
```

This deletes the rendered chart resources, not Cilium CRDs or custom resources,
Hubble TLS Secrets, or the `cilium-secrets` namespace. It does not clean up CNI
files or BPF state on hosts; retire/reprovision the nodes through Omni. Never
run it as an in-place CNI migration or on a cluster still serving workloads.
