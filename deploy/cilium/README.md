# Cilium on `talos-homelab`

## Architecture and access

Cilium 1.18.0 is the only CNI. It provides pod networking and policy enforcement with VXLAN tunneling and Kubernetes IPAM (pod CIDR `10.244.0.0/16`; service CIDR `10.96.0.0/12`). `kubeProxyReplacement: false` leaves service and NodePort forwarding with Talos-managed kube-proxy in nftables mode. Cilium uses Talos-mounted cgroup v2 and does not request `SYS_MODULE`. The pinned chart and Talos overrides are in [`kustomization.yaml`](kustomization.yaml) and [`values-talos-homelab.yaml`](values-talos-homelab.yaml). Do not apply these manifests to k3s.

The December 15, 2026 baseline was Kubernetes v1.37.1 on Talos v1.14.5. Both nodes have the `node-role.kubernetes.io/control-plane` label and `kubernetes.io/os=linux`. Both were Ready and untainted when checked; do not assume the taints stay absent after a reboot. The agent and Envoy run on both nodes and the operator has two replicas.

| Node | LAN IP | Assigned pod CIDR |
| --- | --- | --- |
| `talos-4o5-50m` | `192.168.0.116` | `10.244.1.0/24` |
| `talos-ygs-p79` | `192.168.0.188` | `10.244.0.0/24` |

Omni owns first boot and Talos machine configuration. Argo CD root tracks `main:apps/` with automated prune and self-heal; it creates the child [`cilium`](../../apps/cilium.yaml) Application. The child tracks `main:deploy/cilium` and manually syncs the 20-object Kustomize/Helm render. It uses annotation tracking and server-side apply (SSA), with client-side apply migration, pruning and deletion disabled, shared-resource conflicts rejected, and **no cascade finalizer**. Argo CD does not own kube-proxy, the Hubble TLS Secrets (`kube-system/cilium-ca` and `kube-system/hubble-server-certs`), `cilium-secrets`, or Cilium CRDs/CRs. Helm is a renderer here, not a Cilium release manager.

Run from the repo root in Bash with Git, Kustomize 5.8.3, Helm 4.3.3, a `kubectl` within one minor of the API server, and Python 3 with PyYAML for the render tests. Use authorized `omnictl` and `talosctl` for provisioning and node access. Ensure the renderer can reach `helm.cilium.io` and nodes can pull the rendered images. Before any write, verify the Talos context, API access independent of pod networking, and both node identities:

```bash
export KUBECONFIG="$HOME/.kube/talos-homelab-kubeconfig.yaml" # or your Talos kubeconfig path
ctx=ricjuh-talos-homelab
k() { kubectl --context "$ctx" --request-timeout=30s "$@"; }
k config view --minify -o jsonpath='{.contexts[0].context.cluster}{"\n"}'
k get --raw=/readyz; printf '\n'
k get nodes -o wide
k get nodes -l 'node-role.kubernetes.io/control-plane,kubernetes.io/os=linux' \
  -o 'custom-columns=NODE:.metadata.name,PODCIDR:.spec.podCIDR,TAINTS:.spec.taints'
```

Expect `ricjuh-talos-homelab`, `ok`, both nodes `Ready`, and the pod CIDRs above. If a node is tainted, verify the rendered workloads tolerate it rather than stripping the taint. Confirm authorized Omni/Talos console or API access before an upgrade, not during the outage.

Inspect the host CNI configuration without changing it:

```bash
export TALOSCONFIG="$HOME/.kube/ricjuh-talos-homelab-talosconfig.yaml"
for ip in 192.168.0.116 192.168.0.188; do
  talosctl --context "$ctx" -n "$ip" ls /etc/cni/net.d
  talosctl --context "$ctx" -n "$ip" read /etc/cni/net.d/05-cilium.conflist
done
```

Expect `05-cilium.conflist` as the only config on both nodes, `cniVersion: 0.3.1`, CNI name `cilium`, and one plugin of type `cilium-cni`. Its configured log path is `/var/run/cilium/cilium-cni.log`. Stop if another active CNI configuration is present.

## Install on new Omni nodes

Use a private `template.yaml` for the **new** cluster and set `template_dir` to its absolute directory, outside Git. Confirm the Omni context and intended machine assignments. Render once next to the template; do not overwrite a successful bundle on a retry:

```bash
bash tests/cilium.sh &&
(umask 077; set -o noclobber; ./bootstrap/cilium.sh install > "$template_dir/cilium.yaml")
```

Expect the render test to report 20 GitOps and 23 Omni objects. The install command only writes the first-boot bundle; that file contains fresh TLS private keys. Keep it out of Git and logs. Merge these keys into the template's `kind: Cluster` document; leave Talos kube-proxy enabled.[7]

```yaml
patches:
  - name: disable-flannel
    inline:
      apiVersion: v1alpha1
      kind: KubeFlannelCNIConfig
      $patch: delete
kubernetes:
  manifests:
    - name: cilium
      mode: one-time
      file: cilium.yaml
```

Validate offline, review the dry-run plan for the new cluster, then sync. Stop if the plan touches the serving cluster. Set `cluster_name` to the new template's cluster name:

```bash
omnictl config contexts
omnictl cluster template validate -f "$template_dir/template.yaml"
omnictl cluster template sync --dry-run -f "$template_dir/template.yaml"
# Only after reviewing the plan and confirming the Omni context:
omnictl cluster template sync -f "$template_dir/template.yaml"
omnictl get clusterkubernetesmanifestsstatuses "$cluster_name"
```

On the production baseline, Omni reported `OUT OF SYNC 0` and `TOTAL MANIFESTS 23`. After provisioning, verify node and CNI readiness using the new cluster's kubeconfig and node addresses; the `bootstrap/cilium.sh` live verbs are specifically guarded for `ricjuh-talos-homelab`. Never reapply the first-boot bundle to an existing cluster: it contains replacement TLS keys.

## Adopt a running Omni install (initial rollout only)

1. Run `bash tests/cilium.sh`; expect `Cilium: 20 GitOps objects and 23 Omni bootstrap objects verified`. Run `./bootstrap/cilium.sh --context "$ctx" preflight` **before** adoption. Expect Ready nodes, the two Secrets by name, successful kube-proxy/Cilium rollouts and no SSA spec diff. The Envoy JSON render strips a trailing line feed to match Omni's ConfigMap.
2. After merge, let root create the child Application. Hard-refresh it, confirm the reviewed SHA on `main`, and inspect the Argo diff. Stop if resources are missing or spec/data would change. Do not turn on automated sync, pruning, or cascading deletion.
3. Check out the reviewed SHA and request one non-pruning sync:

   ```bash
   k -n argocd annotate application cilium argocd.argoproj.io/refresh=hard --overwrite
   k -n argocd get application cilium -o jsonpath='{.status.sync.revision}{"\n"}'
   ./bootstrap/cilium.sh --context "$ctx" adopt "$(git rev-parse HEAD)"
   ```

   Wait for the refresh to finish and verify the revision before the last command. `Sync requested for <SHA>; verify operation result and Cilium rollout before proceeding.` is a request acknowledgment, not a successful sync. Do not repeat `adopt` while the DaemonSet has a Cilium tracking annotation.

## Verify after install, sync or recovery

```bash
k -n argocd get applications
k -n argocd get application cilium -o jsonpath='{.status.sync.revision}{" "}{.status.operationState.syncResult.revision}{" "}{.status.operationState.phase}{" "}{.status.operationState.finishedAt}{"\n"}'
k -n kube-system get ds/cilium ds/cilium-envoy ds/kube-proxy deploy/cilium-operator deploy/coredns
k get pods -n kube-system -o wide
k -n kube-system get cm cilium-config -o jsonpath='{.data.kube-proxy-replacement}/{.data.ipam}/{.data.routing-mode}/{.data.tunnel-protocol}/{.data.cni-exclusive}{"\n"}'
k get ciliumnodes
k get ciliumendpoints -A
agents=$(k -n kube-system get pods -l k8s-app=cilium -o name)
for agent in $agents; do
  printf '\n%s\n' "$agent"
  k -n kube-system exec "$agent" -c cilium-agent -- cilium-dbg version
  k -n kube-system exec "$agent" -c cilium-agent -- cilium-dbg status --brief
  k -n kube-system exec "$agent" -c cilium-agent -- cilium-dbg node list
  k -n kube-system exec "$agent" -c cilium-agent -- cilium-dbg endpoint list
done
```

Skip the Argo checks before first adoption. On December 15, 2026 the production adoption (Kanban `t_e9e42f50`) finished at `2026-12-15T11:11:21Z`: `Succeeded` at `96414ee0e7b5a29de857727d2339a5fe03d2b8bc`. All five apps (`argocd`, `cilium`, `external-secrets`, `glance`, `root`) were `Synced`/`Healthy`. Expect the DaemonSets, operator and CoreDNS each 2/2 ready, with their active pods Running. Check Deployment readiness rather than requiring old, terminated operator pods to be Running. The ConfigMap returned `false/kubernetes/tunnel/vxlan/true`.

Use the bundled `cilium-dbg` commands for agent status, nodes and endpoints without installing a workstation CLI. Both agents returned Daemon `1.18.0` and status `OK`; each listed both nodes and the pod CIDRs above, with itself as `local`. Expect live endpoints to report `ready` and workload IPv4 addresses to belong to the respective node's pod CIDR. Endpoint IDs, pod names, and endpoint counts can change. After detach, expect only the four non-Cilium Applications until reattachment. Before declaring adoption complete, count tracked chart objects:

```bash
kustomize build --enable-helm deploy/cilium > cilium-render.yaml
k get -f cilium-render.yaml -o go-template='{{range .items}}{{index .metadata.annotations "argocd.argoproj.io/tracking-id"}}{{"\n"}}{{end}}' | awk '/^cilium:/ {n++} END {print n; exit n!=20}'
```

Expect `20` at the rollout revision. For subsequent releases compare to the new reviewed inventory. The rollout SSA diff was limited to annotation tracking metadata and an operator generation preview; live specs did not change. The non-Cilium workloads stayed healthy.

From a LAN client (diagnostic TLS only; `-k` does not validate the certificate):

```bash
for ip in 192.168.0.116 192.168.0.188; do
  for url in "http://$ip:30080/" "https://$ip:30443/" "http://$ip:30081/"; do
    curl -ksS --max-time 5 -o /dev/null -w '%{url_effective} %{http_code}\n' "$url"
  done
done
```

The rollout confirmed reachability of all six endpoints; the runbook recheck returned `307` (Argo HTTP redirect), `200` (Argo HTTPS), `200` (Glance) on each node.

The rollout also used fresh, non-host-networked test pods in the temporary `cilium-rollout-check` namespace. Repeat the checks with a test namespace and a pod on each node; do not apply test policies to a workload namespace. In the commands below `ns`, `client`, `server` and `server_ip` are the test namespace, client pod (with `nslookup` and `curl`), HTTP server pod on the other node and its fresh pod IP. The server must serve HTTP on port 80. For the API probe use a test ServiceAccount authorized to `get` the `/healthz` and `/readyz` non-resource URLs.

```bash
k -n "$ns" get pod "$client" "$server" -o wide
k -n "$ns" exec "$client" -- nslookup kube-dns.kube-system.svc.cluster.local
k -n "$ns" exec "$client" -- nslookup kubernetes.default.svc.cluster.local
k -n "$ns" exec "$client" -- sh -ec '
  sa=/var/run/secrets/kubernetes.io/serviceaccount
  for path in healthz readyz; do
    curl -fsS --max-time 5 --cacert "$sa/ca.crt" -H "Authorization: Bearer $(cat "$sa/token")" "https://kubernetes.default/$path"
    printf "\n"
  done'
k -n "$ns" exec "$client" -- curl -sS --max-time 5 -o /dev/null -w '%{http_code}\n' http://glance.glance.svc.cluster.local/
k -n "$ns" exec "$client" -- curl -sS --max-time 5 -o /dev/null -w '%{http_code}\n' "http://$server_ip/"
```

Observed: fresh pod IPs `10.244.0.219` on `talos-ygs-p79` and `10.244.1.252` on `talos-4o5-50m` (addresses will vary); DNS returned `10.96.0.10` and `10.96.0.1`; both API probes returned `ok`; Glance and cross-node pod HTTP returned `200`. These are replay commands, not a verbatim rollout transcript.

In the isolated test namespace only, label the test pods and test that policy changes take effect. Confirm the baseline cross-node request above returns `200` before applying either policy.

```bash
k -n "$ns" label pod "$client" cilium-check=client
k -n "$ns" label pod "$server" cilium-check=server
k -n "$ns" apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: cilium-check-deny}
spec:
  podSelector: {}
  policyTypes: [Ingress]
YAML
# Repeat the cross-node curl above after policy convergence: timeout, no HTTP response.
k -n "$ns" apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: cilium-check-allow}
spec:
  podSelector: {matchLabels: {cilium-check: server}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {cilium-check: client}}}]
      ports: [{protocol: TCP, port: 80}]
YAML
# Repeat after policy convergence: HTTP 200.
k -n "$ns" delete networkpolicy cilium-check-deny cilium-check-allow
# Repeat after policy convergence: HTTP 200 (baseline restored).
```

This deny/allow/remove sequence passed in the rollout. Delete the test namespace and any separate RBAC created for the probe when finished.

## Troubleshooting and logs

```bash
k -n kube-system describe ds/cilium
k -n kube-system describe deploy/cilium-operator
k -n kube-system get events --sort-by=.lastTimestamp
k -n kube-system logs -l k8s-app=cilium -c cilium-agent --prefix --since=40m --tail=-1
k -n kube-system logs -l k8s-app=cilium-envoy -c cilium-envoy --prefix --since=40m --tail=-1
for pod in $(k -n kube-system get pods -l name=cilium-operator --field-selector=status.phase=Running -o name); do
  k -n kube-system logs "$pod" -c cilium-operator --prefix --since=40m --tail=-1
done
k -n argocd logs statefulset/argocd-application-controller --since=40m
k -n argocd logs deployment/argocd-repo-server --since=40m
```

Read logs from both nodes. For a restarted container add `--previous` to a pod-specific `kubectl logs` command. The rollout reported zero error/fatal/panic lines in agents and live operator pods in the 40-minute check. After a node taint cycle, stale operator pods can be `ContainerStatusUnknown` even while the Deployment is 2/2 ready. The log loop selects running pods so terminated containers do not abort collection. The recurring kube-apiserver probe `500` on `talos-ygs-p79` also predated adoption; check current API readiness before dismissing a new failure.

- **Pending or no new pod IP:** check pod events, node taints, and `.spec.podCIDR` (`k get nodes -o custom-columns=NODE:.metadata.name,PODCIDR:.spec.podCIDR`); then check the agent on the affected node. Talos can reapply control-plane taints on restart; fix missing tolerations, not the cluster's taints.
- **Pod IP works but DNS/service/NodePort fails:** test the FQDN and direct pod IP separately; check CoreDNS readiness and `k get endpointslices -A`. Short-name BusyBox `nslookup` can mislead; use FQDNs and a real application request. For NodePort, check `k -n kube-system get cm -l k8s-app=kube-proxy -o go-template='{{range .items}}{{index .data "config.conf"}}{{end}}'` for `mode: nftables`, then test both node IPs. Do not switch on Cilium kube-proxy replacement to troubleshoot.
- **Argo sync blocked:** check compared SHA, operation phase, controller log and repo-server render errors. Use the pinned tools (`helm version -c` errors are a Kustomize/Helm mismatch). Treat an unexpected diff or shared-resource conflict as a stop, not a reason to force or prune.

### Identify the affected node and datapath

```bash
k -n kube-system get pods -l k8s-app=cilium -o wide
for node in talos-4o5-50m talos-ygs-p79; do
  pod=$(k -n kube-system get pods -l k8s-app=cilium \
    --field-selector "spec.nodeName=$node,status.phase=Running" -o jsonpath='{.items[0].metadata.name}')
  printf '\n%s: %s\n' "$node" "$pod"
  k -n kube-system exec "$pod" -c cilium-agent -- cilium-dbg status --brief
  k -n kube-system exec "$pod" -c cilium-agent -- cilium-dbg node list
  k -n kube-system exec "$pod" -c cilium-agent -- cilium-health status
done
```

Expect `OK` on both agents, both nodes in each node list, and a fresh `Cluster health: 2/2 reachable` with `1/1` for each host and endpoint. `cilium-health` shows the last probe, not a live application request.[6] A failed or empty pod lookup is not healthy. Use `k -n kube-system describe pod "$pod"` and `k -n kube-system logs "$pod" -c cilium-agent --previous` on the failed pod (the latter requires a terminated previous container). Inspect image pulls, mounts, BPF errors and the failing init container with `-c` and its name from `describe`.

- **`FailedCreatePodSandBox`:** compare the affected node's CNI config, plugin, CRI and kubelet logs below. If `.spec.podCIDR` is missing, investigate node CIDR allocation before touching Cilium. If `05-cilium.conflist` is missing or the plugin cannot reach its agent, inspect the agent's init containers and readiness. Do not copy host CNI files between nodes.
- **Cross-node reachability/policy failure:** if only remote endpoints fail, compare both agents' `cilium-health status --verbose` and the node routes/underlay before changing policy. If agents and health probes are both green, check the affected workload's endpoint (`cilium-dbg endpoint list` from its node's agent) and applicable policies (`k get networkpolicies,ciliumnetworkpolicies -A`; `k get ciliumclusterwidenetworkpolicies`). Check access against the intended policy, not by disabling it.

### Where the logs are

| Source | Where to read it |
| --- | --- |
| Agent, Envoy, operator and Cilium init containers | Container stdout/stderr via `kubectl logs`. On the node: `/var/log/pods/kube-system_<pod>_<uid>/<container>/` for CRI log files; also check `/var/log/containers/` for the node's container log links. Kubernetes exposes only the latest log file via `kubectl logs`.[4] |
| CNI plugin (`ADD`/`DEL`), per node | `/var/run/cilium/cilium-cni.log`, set by `/etc/cni/net.d/05-cilium.conflist` on both Talos nodes. This is separate from the agent container log. Collect it before a reboot. |
| Talos kubelet/runtime/kernel | `/var/log/kubelet.log`, `/var/log/cri.log`, `/var/log/containerd.log` and `/var/log/kernel.log`; use `talosctl logs` and `talosctl dmesg`. Talos does not use systemd/journald. |
| Other **systemd** Kubernetes hosts (not this cluster) | Kubelet/containerd service logs typically go to journald: `sudo journalctl -u kubelet -u containerd --since '40 minutes ago'`. This does not replace container or plugin logs.[4] |

Use the node that hosted the failing pod. If Kubernetes logging is unavailable, go directly to Talos, or use the Omni console if Talos API access is lost:

```bash
export TALOSCONFIG="$HOME/.kube/ricjuh-talos-homelab-talosconfig.yaml"
t() { talosctl --context "$ctx" "$@"; }
for ip in 192.168.0.116 192.168.0.188; do
  t -n "$ip" ls /var/log/pods
  t -n "$ip" ls /var/log/containers
  t -n "$ip" read /etc/cni/net.d/05-cilium.conflist
  t -n "$ip" read /var/run/cilium/cilium-cni.log | tail -n 100
  t -n "$ip" logs kubelet --tail 100
  t -n "$ip" logs cri --tail 100
  t -n "$ip" dmesg | tail -n 100
done
```

Expect the config to name `cilium-cni` and its log path on both nodes, with no recurring sandbox setup failures around the incident time. If the Kubernetes API is down, use `t -n "$ip" ls /var/log/pods` to find the pod/UID directory, then `t -n "$ip" ls` on the specific container directory and `t -n "$ip" read` on the file printed by `ls`. Collect logs for the incident window (including previous containers and rotated files where available); redact before sharing.

## Upgrade and version rollback

First compare the **currently deployed** chart revision to the live ConfigMap, not the upgrade candidate:

```bash
live_config=$(mktemp)
k -n kube-system get cm cilium-config -o json > "$live_config" &&
  python3 tests/cilium-render.py "$live_config"
```

At the initial adoption this comparison passed. The December 15, 2026 recheck found two live-only keys: `enable-l2-announcements: "true"` and `l2-announcements-interface: ens18`. Argo still reported `Synced`/`Healthy`, but the exact ConfigMap test returned `Live cilium-config data differs`. **Stop before an upgrade or version rollback** until the cluster owner has reviewed the live settings and either captured them in the recovery baseline or approved their removal. Do not infer L2 functionality from these keys: kube-proxy replacement remained disabled.

Test upgrades and downgrades between supported versions in staging. Follow the target release's required pre-flight and version-specific notes; bring the current minor to its latest patch before moving one minor at a time. Review `upgradeCompatibility` for the original installed minor, and do not assume that a reverse chart diff undoes CRD/schema or new-feature changes.[3] Keep the chart pins in `kustomization.yaml` and `bootstrap/cilium.sh` in lockstep; run `bash tests/cilium.sh`. Save the known-good SHA and its rendered YAML outside the working tree before changing production. Plan any removal of obsolete objects or CRD migration separately. Do not use Helm to modify this installation.

### Capture the known-good state before the change

Run the access checks and the Talos CLI setup above first. Use an authorized workstation with encrypted home storage and `yq` v4 for machine-config export. Note that the machine-config export reads the sensitive `MachineConfigs.config.talos.dev` resource and is denied unless the talosconfig token carries that read permission (a bootstrapped admin token does); the block treats that as a warning, not a failure, so the etcd snapshot below still completes. The snapshot and machine configs contain secrets. Stop if anything else fails, if a sync is in progress, or if the live images, CNI mode or chart diff do not match the reviewed healthy baseline.

```bash
backup=$(mktemp -d "$HOME/cilium-backup.XXXXXXXX")
(
  set -euo pipefail
  umask 077
  test -d "$backup"
  test "$(k -n argocd get application cilium -o jsonpath='{.status.sync.status}/{.status.health.status}')" = Synced/Healthy
  operation=$(k -n argocd get application cilium -o jsonpath='{.operation}')
  test -z "$operation"
  known_good=$(k -n argocd get application cilium -o jsonpath='{.status.sync.revision}')
  test -n "$known_good"
  git fetch origin main
  git worktree add --detach "$backup/repo" "$known_good"
  (cd "$backup/repo" && kustomize build --enable-helm deploy/cilium) > "$backup/cilium.yaml"
  git worktree remove "$backup/repo"
  printf '%s\n' "$known_good" > "$backup/revision"
  k -n argocd get application root cilium -o yaml > "$backup/applications.yaml"
  k -n kube-system get cm cilium-config -o yaml > "$backup/cilium-config.yaml"
  k -n kube-system get ds/cilium ds/cilium-envoy deploy/cilium-operator \
    -o custom-columns='NAME:.metadata.name,IMAGES:.spec.template.spec.containers[*].image' > "$backup/images.txt"
  for ip in 192.168.0.116 192.168.0.188; do
    t -n "$ip" service etcd
    t -n "$ip" read /etc/cni/net.d/05-cilium.conflist > "$backup/cni-$ip.conflist"
    # Machine config is a SENSITIVE Talos resource. The Omni-managed talosconfig token
    # frequently lacks read access to MachineConfigs.config.talos.dev; a hard failure here
    # would abort this block under set -e/pipefail and skip the etcd snapshot below. Keep it
    # non-fatal: a bootstrapped admin talosconfig can export it, otherwise the preserved
    # Omni template/cluster config is the authoritative spec (see below).
    if ! t -n "$ip" get mc v1alpha1 -o yaml 2> "$backup/machine-$ip.export.err" \
      | yq eval --exit-status '.spec' - > "$backup/machine-$ip.yaml"; then
      echo "WARN: machine-config export denied for $ip (needs read access to MachineConfigs.config.talos.dev, e.g. a bootstrapped admin talosconfig). Restore that node's authoritative spec from the preserved Omni template/cluster config. See machine-$ip.export.err."
      rm -f "$backup/machine-$ip.yaml"
    fi
  done
  t -n 192.168.0.116 etcd snapshot "$backup/etcd.snapshot"
  test -s "$backup/etcd.snapshot"
  (cd "$backup" && sha256sum revision images.txt *.yaml *.conflist etcd.snapshot > SHA256SUMS && sha256sum -c SHA256SUMS)
) && printf 'Verified rollback backup: %s\n' "$backup"
```

Expect both etcd services healthy, a nonempty snapshot and all checksum lines `OK`.[5] If a machine-config export prints the warning above, its `.export.err` file records the denial and that node's `machine-$ip.yaml` is omitted from the checksum; treat the preserved Omni template/cluster config as the authoritative machine spec for that node in disaster recovery. Transfer the directory to approved encrypted off-host storage, verify `sha256sum -c SHA256SUMS` there, and record its location and revision in the change record without attaching the files. Preserve the matching private Omni template and patches in the same restricted backup system. The snapshot and machine configs are **cluster disaster recovery only**, not Cilium rollback steps. Do not restore them (or copy the captured `.conflist` files back) for a failed chart update.

### Deploy the reviewed upgrade

After merging the reviewed upgrade, check out that exact SHA. Hard-refresh and inspect the Argo diff as above, confirm API/console access and no in-flight operation, then during the maintenance window run:

```bash
./bootstrap/cilium.sh --context "$ctx" upgrade "$(git rev-parse HEAD)"
```

Expect the same `Sync requested` acknowledgment. Stop or roll back if sync fails or Cilium, pod scheduling, DNS, policy or service traffic regresses. Wait for `Succeeded` at the requested SHA and rerun the verification checks.

### Restore the previous chart and values through Git

For a **compatible version/config rollback** of the current layout, use the saved backup path in `backup` (in a new shell, set it to the path recorded above). Start from a clean working tree:

```bash
(
  set -euo pipefail
  test -z "$(git status --porcelain)"
  known_good=$(<"$backup/revision")
  (cd "$backup" && sha256sum -c SHA256SUMS)
  git fetch origin main
  git switch -c rollback/cilium --no-track origin/main
  git restore --source="$known_good" --staged --worktree -- \
    deploy/cilium/kustomization.yaml deploy/cilium/values-talos-homelab.yaml bootstrap/cilium.sh
  kustomize build --enable-helm deploy/cilium > "$backup/rollback-render.yaml"
  cmp "$backup/cilium.yaml" "$backup/rollback-render.yaml"
  bash tests/cilium.sh
  git diff --cached --check
  git diff --cached --stat
)
```

Expect `cmp` to be silent. If the upgrade added resources or template files or changed Argo settings, review those paths and require the exact matching render before proceeding; matching renders alone do not prove that new CRDs or policies are downgrade-compatible. Review the staged diff, then `git commit -m 'fix(cilium): restore last known-good chart and values'` and `git push -u origin rollback/cilium`. Merge only the reviewed rollback. Use the SHA of the **merged rollback commit**, not the previous installed SHA:

```bash
git fetch origin main
git switch --detach origin/main
k -n argocd annotate application cilium argocd.argoproj.io/refresh=hard --overwrite
k -n argocd get application cilium -o jsonpath='{.status.sync.revision}{"\n"}'
git rev-parse HEAD
```

Wait for the refresh, confirm the two SHAs match the merged rollback, and review the reverse diff in Argo. Then run `./bootstrap/cilium.sh --context "$ctx" upgrade "$(git rev-parse HEAD)"`. The command accepts a reviewed non-empty SSA diff but refuses to sync if the live health checks fail; use the approved break-glass path below instead of bypassing validation. Do not run Helm rollback or roll back only the DaemonSet.

### Break-glass recovery when the normal sync is blocked

Use only with incident approval, a working Kubernetes API endpoint independent of pod networking, and a release-compatible last-known-good **GitOps** render. If an Argo operation is active, stop it via Argo and confirm it is idle before applying anything; if the controller is unreachable, coordinate to prevent a pending operation from racing the recovery. If the API is down, use Omni/Talos to restore control-plane access first. Never apply the first-boot bundle or force SSA conflicts blindly. For the original adoption baseline, rehearse from a separate worktree:

```bash
known_good=96414ee0e7b5a29de857727d2339a5fe03d2b8bc
recovery_dir=$(mktemp -d)
git worktree add --detach "$recovery_dir/repo" "$known_good"
(cd "$recovery_dir/repo" && kustomize build --enable-helm deploy/cilium) > "$recovery_dir/cilium.yaml"
k apply --server-side --dry-run=server --field-manager=argocd-controller -f "$recovery_dir/cilium.yaml"
```

Expect 20 `serverside-applied (server dry run)` lines at that SHA. For a later release use the checksummed `"$backup/cilium.yaml"` in both the dry-run and real apply, and compare the inventory to that release. Stop on any conflict or unexpected resource. Check `k -n argocd get application cilium -o jsonpath='{.operation}{"\n"}'` again just before the apply: expect no payload. If the reviewed dry run passes and recovery is authorized, run `k apply --server-side --field-manager=argocd-controller -f "$recovery_dir/cilium.yaml"`. Align Git with the restored state before resuming manual Argo sync. Remove the worktree when it is no longer needed: `git worktree remove "$recovery_dir/repo"`.

### Verify recovery and know when to escalate

```bash
(
  set -euo pipefail
  for workload in ds/cilium ds/cilium-envoy deploy/cilium-operator; do
    k -n kube-system --request-timeout=0 rollout status "$workload" --timeout=5m
  done
  k -n kube-system get ds/cilium ds/cilium-envoy deploy/cilium-operator \
    -o custom-columns='NAME:.metadata.name,IMAGES:.spec.template.spec.containers[*].image' | diff -u "$backup/images.txt" -
  k get --raw=/readyz; printf '\n'
  k get nodes -o wide
)
```

Expect all three rollouts successful, no image diff (`v1.18.0` agent/operator at the adoption baseline), `ok`, and both nodes `Ready`. On a normal Git rollback also require the Cilium operation to report `Succeeded` at the merged rollback SHA and the app to be `Synced`/`Healthy`. After break-glass the app can be OutOfSync until Git matches. Repeat the per-node Cilium checks and [network verification](#verify-after-install-sync-or-recovery), including **fresh** non-host-networked pods on both nodes, DNS, service and cross-node traffic, policy, and LAN NodePorts. Do not declare recovery if any check fails.

Escalate immediately to the Talos/Omni cluster owner and Argo CD operator if API readiness or etcd quorum is lost, the pinned render cannot be admitted, one node does not recover within the rollout timeout, or cross-node traffic/policy still fails. Record UTC times, affected nodes, intended and actual Git SHAs and image digests, Argo phase, events and sanitized logs. Preserve the backup; do not reboot both control planes, reset Cilium state, delete CRDs, install Flannel, or restore etcd as incident trial-and-error. The original CNI was already Cilium 1.18.0; there is no previous Flannel state to restore on this cluster. If quorum cannot be restored, hand off to the Talos disaster-recovery procedure.[5]

## Roll back adoption: detach Argo CD, keep Cilium running

This reverses **ownership only**, not a chart upgrade or CNI migration. Use it if the GitOps handoff itself must be undone. Capture the render at the last successful sync SHA, not at current `main`. Run the following in the same shell you will use for the after-detach inventory. Stop if any command fails:

```bash
detach_dir=$(mktemp -d)
inventory() {
  k get -f "$detach_dir/cilium.yaml" -o go-template='{{range .items}}{{.kind}}{{"/"}}{{.metadata.namespace}}{{"/"}}{{.metadata.name}}{{" "}}{{.metadata.uid}}{{"\n"}}{{end}}' | sort
}
set -o pipefail
(
  set -euo pipefail
  test "$(k -n argocd get application cilium -o jsonpath='{.status.operationState.phase}')" = Succeeded
  installed=$(k -n argocd get application cilium -o jsonpath='{.status.operationState.syncResult.revision}')
  test -n "$installed"
  git fetch origin main
  git worktree add --detach "$detach_dir/repo" "$installed"
  (cd "$detach_dir/repo" && kustomize build --enable-helm deploy/cilium) > "$detach_dir/cilium.yaml"
  git worktree remove "$detach_dir/repo"
  inventory > "$detach_dir/before.txt"
  test -s "$detach_dir/before.txt"
  k -n argocd get application root cilium -o 'custom-columns=NAME:.metadata.name,FINALIZERS:.metadata.finalizers,OWNERS:.metadata.ownerReferences,AUTOMATED:.spec.syncPolicy.automated,OPERATION:.operation,DELETING:.metadata.deletionTimestamp'
)
```

Expect 20 lines in `"$detach_dir/before.txt"` at the rollout baseline. Keep the directory until you have compared the before and after inventories.

1. Expect root prune/self-heal enabled, `cilium` manual, and no child finalizer, owner reference, active operation or deletion timestamp. Stop if this is not true. `Delete=false` is not a substitute for confirming the absence of an Argo resource finalizer.[1]
2. Remove only `- cilium.yaml` from [`apps/kustomization.yaml`](../../apps/kustomization.yaml) in the reviewed rollback commit. Leave `deploy/cilium` and the live objects alone. `kustomize build apps` must list `argocd`, `external-secrets`, `glance` but no `cilium` Application at the rollout baseline. Before merging, review root's diff: only the child Application should go away. Do **not** click cascade delete or sync the child with prune.
3. Merge the reviewed commit. Let root prune the child Application; verify root reached the rollback SHA and that all Cilium objects retain their UIDs:

   ```bash
   k -n argocd get application root -o jsonpath='{.status.sync.revision}{" "}{.status.sync.status}{"\n"}'
   k -n argocd get application cilium --ignore-not-found -o name
   inventory > "$detach_dir/after.txt" && diff -u "$detach_dir/before.txt" "$detach_dir/after.txt"
   k -n kube-system get ds/cilium ds/cilium-envoy deploy/cilium-operator
   ```

   Expect the rollback SHA and `Synced`, no child output, no inventory diff, and all three Cilium workloads still 2/2 ready. Rerun the network checks. If root has synced the exact detach SHA but the child persists, recheck prerequisites before making a manual `k -n argocd delete application cilium --cascade=orphan --wait=false` request. Do not manually delete the child while root still declares it.
4. Until reattachment, the operator owns changes to the still-running CNI. To reattach, restore the root entry in Git and verify that root recreated the child, then review the live diff. If the DaemonSet retains `cilium:apps/DaemonSet:kube-system/cilium`, use the `upgrade` sync path only after a no-spec-diff review (`adopt` rejects existing tracking). Use `adopt` only if no chart objects are tracked; stop on mixed or conflicting ownership.

### Rollback rehearsal evidence (December 15, 2026)

- In a disposable worktree at the exact rollout SHA, `git revert -m 1 --no-commit 96414ee0e7b5a29de857727d2339a5fe03d2b8bc` rendered only the three other child Applications; `git diff --cached --exit-code 96414ee^1 -- apps` was clean. This was a rehearsal of the historical root transition, not an instruction to revert all adoption files today.
- The Talos API accepted `k -n argocd delete application cilium --cascade=orphan --dry-run=server --wait=false` with `application.argoproj.io "cilium" deleted from argocd namespace (server dry run)`. The real child kept its UID, all 20 objects remained tracked, and agents, Envoy and operator stayed 2/2 ready. API dry run does not persist deletion or exercise root prune/finalization.[2]
- In a disposable clone, enabling Cilium debug changed the render. Restoring the three named chart/lifecycle paths returned it byte-for-byte to the rollout artifact; the render tests passed. All 20 resources in that restored render passed SSA server dry run with the Argo field manager. Both agents returned `OK` and reported `2/2 reachable` in the read-only health check.
- Independent re-verification (fresh run, same day): a true-revert Git rollback in a disposable clone (a values change merged to a scratch `main`, then the documented restore procedure run verbatim) returned the render byte-for-byte to the known-good artifact (`cmp` silent, `bash tests/cilium.sh` 20 GitOps / 23 Omni objects, exit 0). The live ConfigMap drift remained exactly `enable-l2-announcements`/`l2-announcements-interface` (141 live vs 139 repo keys); the break-glass render passed 20/20 SSA server dry run with the Argo field manager; the orphan-delete server dry run was accepted; and all 20 tracked object UIDs were unchanged before/after with both agents still 1.18.0 and 2-of-2 reachable.
- No production apply, downgrade, detach, uninstall, or etcd snapshot/restore was performed in this rehearsal. The dry runs verify the Git path, object inventory, and API admission, not controller-driven detach or datapath recovery. Rehearse those on a disposable Talos cluster before treating a downgrade as end-to-end tested.

## Uninstall (retired cluster only)

Never uninstall to roll back adoption or migrate an active cluster: Cilium is its only CNI. If the cluster is being destroyed outright, retire it in Omni rather than deleting the CNI first. If chart removal is required as part of decommissioning, use this order with the retirement approval, independent console/API access and the **last installed** revision checked out:

1. Move workloads and their data off the cluster. Verify cutover and backups before removing the old workloads; cordoning alone does not evacuate running pods. Review remaining pods with `k get pods -A -o wide`.
2. Verify Omni will not rebootstrap Cilium on these nodes. Follow [detach without cascade](#roll-back-adoption-detach-argo-cd-keep-cilium-running) and verify that root no longer declares `cilium` and the child Application is absent. Keep the Kubernetes API and Talos access available.
3. Cordon every node, verify `SchedulingDisabled`, then remove the chart resources only:

   ```bash
   k cordon talos-4o5-50m talos-ygs-p79
   k get nodes
   # Continue only after every node shows SchedulingDisabled.
   ./bootstrap/cilium.sh --context "$ctx" uninstall --cluster-retired
   k -n kube-system get ds/cilium ds/cilium-envoy deploy/cilium-operator --ignore-not-found -o name
   ```

   Expect chart resource `deleted` lines and no output from the final check. Reruns ignore missing objects. The script refuses if the child still exists, any node is schedulable, or the render includes protected resources.
4. Retire or reprovision the nodes through Omni. Chart removal does not clean up Cilium CRDs/CRs, TLS Secrets, `cilium-secrets`, host CNI files or BPF state. Do not repurpose these nodes in place based on this uninstall alone. This destructive sequence was not run on the serving cluster.

## Sources

[1] https://argo-cd.readthedocs.io/en/stable/user-guide/app_deletion
[2] https://kubernetes.io/docs/reference/using-api/api-concepts
[3] https://docs.cilium.io/en/v1.18/operations/upgrade
[4] https://kubernetes.io/docs/concepts/cluster-administration/logging
[5] https://docs.siderolabs.com/talos/v1.14/build-and-extend-talos/cluster-operations-and-maintenance/disaster-recovery
[6] https://raw.githubusercontent.com/cilium/cilium/v1.18.0/Documentation/operations/troubleshooting.rst
[7] https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium
