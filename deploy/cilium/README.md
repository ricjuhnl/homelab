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

Expect the render test to report 20 GitOps and 23 Omni objects. The install command only writes the first-boot bundle; that file contains fresh TLS private keys. Keep it out of Git and logs. Merge these keys into the template's `kind: Cluster` document; leave Talos kube-proxy enabled.[4]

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

On Talos, pod logs are under `/var/log/pods/kube-system_<pod>_<uid>/<container>/` on the node. If the Kubernetes log API is unavailable, use an authorized Talos endpoint (or Omni console if API access is lost):

```bash
export TALOSCONFIG="$HOME/.kube/ricjuh-talos-homelab-talosconfig.yaml"
talosctl --context "$ctx" -n 192.168.0.116 ls /var/log/pods
talosctl --context "$ctx" -n 192.168.0.116 logs kubelet --tail 100
talosctl --context "$ctx" -n 192.168.0.116 dmesg
```

Repeat with `192.168.0.188` if affected. Check kubelet for CNI sandbox failures and kernel logs for BPF or mount errors. Redact Secrets, tokens and sensitive addresses before sharing logs.

## Upgrade and version rollback

First compare the **currently deployed** chart revision to the live ConfigMap, not the upgrade candidate:

```bash
live_config=$(mktemp)
k -n kube-system get cm cilium-config -o json > "$live_config" &&
  python3 tests/cilium-render.py "$live_config"
```

At the initial adoption this comparison passed. The December 15, 2026 recheck found two live-only keys: `enable-l2-announcements: "true"` and `l2-announcements-interface: ens18`. Argo still reported `Synced`/`Healthy`, but the exact ConfigMap test returned `Live cilium-config data differs`. **Stop before an upgrade or version rollback** until the cluster owner has reviewed the live settings and either captured them in the recovery baseline or approved their removal. Do not infer L2 functionality from these keys: kube-proxy replacement remained disabled.

Test upgrades and downgrades between supported versions in staging. Follow the target release's required pre-flight and version-specific notes; bring the current minor to its latest patch before moving one minor at a time. Review `upgradeCompatibility` for the original installed minor, and do not assume that a reverse chart diff undoes CRD/schema or new-feature changes.[3] Keep the chart pins in `kustomization.yaml` and `bootstrap/cilium.sh` in lockstep; run `bash tests/cilium.sh`. Save the known-good SHA and its rendered YAML outside the working tree before changing production. Plan any removal of obsolete objects or CRD migration separately. Do not use Helm to modify this installation.

After merging the reviewed upgrade, check out that exact SHA. Hard-refresh and inspect the Argo diff as above, confirm API/console access and no in-flight operation, then during the maintenance window run:

```bash
./bootstrap/cilium.sh --context "$ctx" upgrade "$(git rev-parse HEAD)"
```

Expect the same `Sync requested` acknowledgment. Stop or roll back if sync fails or Cilium, pod scheduling, DNS, policy or service traffic regresses. Wait for `Succeeded` at the requested SHA and rerun the verification checks. For a **compatible version/config rollback**, revert just the bad Cilium change on a branch off `main` (`git revert <bad-commit>` for a normal commit; use `git revert -m 1 <bad-merge>` only after checking parent 1 and the complete diff). If mixed with unrelated changes, restore only the reviewed chart, values and matching bootstrap pin from the last good revision. Merge the reviewed revert, refresh, check out the **new revert SHA**, inspect the reverse diff and run the same `upgrade` command. It accepts a reviewed non-empty SSA diff but will refuse to sync if the live health checks fail. Do not run Helm rollback or roll back only the DaemonSet.

### Break-glass recovery when the normal sync is blocked

Use only with incident approval, a working Kubernetes API endpoint independent of pod networking, and a release-compatible last-known-good **GitOps** render. If an Argo operation is active, stop it via Argo and confirm it is idle before applying anything; if the controller is unreachable, coordinate to prevent a pending operation from racing the recovery. If the API is down, use Omni/Talos to restore control-plane access first. Never apply the first-boot bundle or force SSA conflicts blindly. For the original adoption baseline, rehearse from a separate worktree:

```bash
known_good=96414ee0e7b5a29de857727d2339a5fe03d2b8bc
recovery_dir=$(mktemp -d)
git worktree add --detach "$recovery_dir/repo" "$known_good"
(cd "$recovery_dir/repo" && kustomize build --enable-helm deploy/cilium) > "$recovery_dir/cilium.yaml"
k apply --server-side --dry-run=server --field-manager=argocd-controller -f "$recovery_dir/cilium.yaml"
```

Expect 20 `serverside-applied (server dry run)` lines at that SHA. Stop on any conflict or unexpected resource. If the reviewed dry run passes and recovery is authorized, run `k apply --server-side --field-manager=argocd-controller -f "$recovery_dir/cilium.yaml"` and inspect the three Cilium rollouts and network checks. Align Git with the restored state before resuming the Argo sync path. If workloads still fail, escalate rather than deleting Cilium or its CRDs. Remove the worktree when it is no longer needed: `git worktree remove "$recovery_dir/repo"`.

## Roll back adoption: detach Argo CD, keep Cilium running

This reverses **ownership only**, not a chart upgrade or CNI migration. Use it if the GitOps handoff itself must be undone. Capture the current Cilium render and its live object UIDs using the exact installed SHA:

```bash
inventory() {
  k get -f cilium-render.yaml -o go-template='{{range .items}}{{.kind}}{{"/"}}{{.metadata.namespace}}{{"/"}}{{.metadata.name}}{{" "}}{{.metadata.uid}}{{"\n"}}{{end}}' | sort
}
set -o pipefail
inventory > cilium-before.txt
k -n argocd get application root cilium -o 'custom-columns=NAME:.metadata.name,FINALIZERS:.metadata.finalizers,OWNERS:.metadata.ownerReferences,AUTOMATED:.spec.syncPolicy.automated,OPERATION:.operation,DELETING:.metadata.deletionTimestamp'
```

1. Expect root prune/self-heal enabled, `cilium` manual, and no child finalizer, owner reference, active operation or deletion timestamp. Stop if this is not true. `Delete=false` is not a substitute for confirming the absence of an Argo resource finalizer.[1]
2. Remove only `- cilium.yaml` from [`apps/kustomization.yaml`](../../apps/kustomization.yaml) in the reviewed rollback commit. Leave `deploy/cilium` and the live objects alone. `kustomize build apps` must list `argocd`, `external-secrets`, `glance` but no `cilium` Application at the rollout baseline. Before merging, review root's diff: only the child Application should go away. Do **not** click cascade delete or sync the child with prune.
3. Merge the reviewed commit. Let root prune the child Application; verify root reached the rollback SHA and that all Cilium objects retain their UIDs:

   ```bash
   k -n argocd get application root -o jsonpath='{.status.sync.revision}{" "}{.status.sync.status}{"\n"}'
   k -n argocd get application cilium --ignore-not-found -o name
   inventory > cilium-after.txt
   diff -u cilium-before.txt cilium-after.txt
   k -n kube-system get ds/cilium ds/cilium-envoy deploy/cilium-operator
   ```

   Expect the rollback SHA and `Synced`, no child output, no inventory diff, and all three Cilium workloads still 2/2 ready. Rerun the network checks. If root has synced the exact detach SHA but the child persists, recheck prerequisites before making a manual `k -n argocd delete application cilium --cascade=orphan --wait=false` request. Do not manually delete the child while root still declares it.
4. Until reattachment, the operator owns changes to the still-running CNI. To reattach, restore the root entry in Git and verify that root recreated the child, then review the live diff. If the DaemonSet retains `cilium:apps/DaemonSet:kube-system/cilium`, use the `upgrade` sync path only after a no-spec-diff review (`adopt` rejects existing tracking). Use `adopt` only if no chart objects are tracked; stop on mixed or conflicting ownership.

### Rollback rehearsal evidence (December 15, 2026)

- In a disposable worktree at the exact rollout SHA, `git revert -m 1 --no-commit 96414ee0e7b5a29de857727d2339a5fe03d2b8bc` rendered only the three other child Applications; `git diff --cached --exit-code 96414ee^1 -- apps` was clean. This was a rehearsal of the historical root transition, not an instruction to revert all adoption files today.
- The Talos API accepted `k -n argocd delete application cilium --cascade=orphan --dry-run=server --wait=false` with `application.argoproj.io "cilium" deleted from argocd namespace (server dry run)`. The real child kept its UID, all 20 objects remained tracked, and agents, Envoy and operator stayed 2/2 ready. API dry run does not persist deletion or exercise root prune/finalization.[2]
- The break-glass render matched the production rollout artifact byte-for-byte, and all 20 resources passed SSA server dry run with the Argo field manager. No apply, downgrade, detach, or uninstall was performed on the serving cluster; controller-driven detach and datapath recovery still need a rehearsal on a disposable Talos cluster before being treated as end-to-end tested.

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
[4] https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium
