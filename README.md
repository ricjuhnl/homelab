# homelab — GitOps for the `talos-homelab` cluster

Deployment repo for the Talos cluster (`talos-homelab`, Omni
eu-central-2). Stack: **Argo CD** (GitOps) + **Helm** (charts) + **Kustomize**
(composition) + **External Secrets Operator** (secrets, provider-agnostic).

## Layout

```
apps/                     # app-of-apps: ONE ArgoCD Application per workload
  kustomization.yaml      #   lists the Applications (consumed by the root app)
  argocd.yaml             #   Argo CD itself
  external-secrets.yaml   #   ESO core, no provider yet
  gateway-api.yaml        #   Gateway API v1.7.0 CRDs (standard channel)
  cert-manager.yaml       #   cert-manager (pinned chart)
  traefik.yaml            #   Traefik as the Gateway API implementation
  homelab-edge.yaml       #   Gateway, issuer, certificates, dashboard route
  cilium.yaml             #   Cilium, manual sync only
  glance.yaml             #   Glance dashboard (Kustomize)
  glance/                 #   Glance workload manifests and dashboard config
bootstrap/
  root-app.yaml           # the single "root" Application (app-of-apps entry)
  install-argocd.sh       # one-time Argo CD install + root app apply
  cilium.sh               # render Omni bootstrap; check, sync, or decommission Cilium
  examples/               # bootstrap Secret shapes — never synced
deploy/
  argocd/                 # pinned argo-cd chart + Helm values
  cilium/                 # pinned Cilium chart + Talos values
  external-secrets/       # pinned external-secrets chart + Helm values
    examples/             # provider templates (vault / bitwarden) — not synced
  gateway-api/            # upstream Gateway API standard-install v1.7.0
  cert-manager/           # pinned cert-manager chart + Helm values
  traefik/                # pinned traefik chart + Gateway API values
  homelab-edge/           # GatewayClass/Gateway/issuer/certs/dashboard route
```

**Pattern (app-of-apps).** One `Application` per workload lives in `apps/`. A
single `root` `Application` (created once at bootstrap) points at `apps/` and
materialises every child listed in `apps/kustomization.yaml`.
Each Application points to its own Kustomize directory. Argo CD's
repo-server uses `--enable-helm` to render the pinned charts in `helmCharts`.
It needs network access to the Git repo and the chart repositories.

## Quick start (first time only)

After merging to `main`, run from a machine with `kubectl` and `helm` pointed
at the Talos cluster:

```bash
export KUBECONFIG=/path/to/talos.kubeconfig
./bootstrap/install-argocd.sh
```

This installs `argocd/argo-cd` using `deploy/argocd/values.yaml` (including
`--enable-helm`) and applies the `root` Application. If the repo is private,
register `https://github.com/ricjuhnl/homelab.git` in **Settings →
Repositories** using a
dedicated GitHub token scoped to this repo with **Contents: read-only**. Do not
reuse a maintainer's write token or commit the repository credentials.

Once Argo CD can read the repo, `root` tracks `main` and syncs `apps/`. The
`argocd` child reconciles the already-installed resources using the same
chart, release name, namespace and values. Once it is Synced/Healthy, change
Argo CD through Git only; don't run Helm upgrades or uninstall the bootstrap
release. Argo CD manages the resources, not Helm's release history. Keep the
bootstrap chart pin in sync with `deploy/argocd/kustomization.yaml`.
Treat write access to `main` as cluster-admin access and review changes before
merging.

## Argo CD access

- **URL:** `https://<node-ip>:30443` from the trusted LAN only. Find the node's
  LAN IP (`InternalIP`) with `kubectl get nodes -o wide`. Don't expose
  the NodePort to the internet. Alternatively run
  `kubectl -n argocd port-forward svc/argocd-server 8080:443` and open
  `https://localhost:8080`. The default certificate is self-signed. Verify its
  fingerprint before submitting credentials, or install a trusted certificate.
- **User:** `admin`
- **Initial password** (auto-generated, not in git):
  ```bash
  kubectl -n argocd get secret argocd-initial-admin-secret \
    -o jsonpath='{.data.password}' | base64 -d
  ```
  Change the password after first login, then delete `argocd-initial-admin-secret`.

> If Argo CD breaks, revert the bad commit first. If it cannot reconcile the
> revert, recover from the last known-good checkout with the bootstrap script
> and a working Talos kubeconfig.

## Add the next app

1. Make a `deploy/<app>/kustomization.yaml` with `resources` for plain manifests
   or `helmCharts` and a `values.yaml` for a pinned Helm chart.
2. Add `apps/<app>.yaml`:
   ```yaml
   apiVersion: argoproj.io/v1alpha1
   kind: Application
   metadata:
     name: <app>
     namespace: argocd
   spec:
     project: default
     source:
       repoURL: https://github.com/ricjuhnl/homelab.git
       targetRevision: main
       path: deploy/<app>
     destination:
       server: https://kubernetes.default.svc
       namespace: <app>
     syncPolicy:
       automated: { prune: true, selfHeal: true }
       syncOptions: [CreateNamespace=true]
   ```
3. Add `<app>.yaml` to `resources` in `apps/kustomization.yaml`.
4. Render the root and workload (see Verification), then merge to `main`.

## Secrets (ESO, provider-agnostic)

ESO installs only the operator, CRDs, webhook and certificate controller.
The [provider and consumer examples](deploy/external-secrets/README.md) are
not synced. Pick Bitwarden Secrets Manager or Vault, provision auth out of
band, then enable the matching store and either an `ExternalSecret` or a
`ClusterExternalSecret`. Keep the workload's Secret name and keys unchanged
if switching providers.

The [bootstrap Secret shapes](bootstrap/examples/bootstrap-secret.example.yaml)
contain no credentials and must never be applied as-is. Provision the private
repo credential and any initial provider credential manually; ESO cannot
retrieve the credentials it needs to start. Use ESO for workload secrets once
the store is ready. Argo CD generates its own initial admin credential; do not
commit or replace it with a placeholder.

## Glance

Dashboard at `http://<node-ip>:30081` on the trusted LAN only (no login or
TLS). Also served through the edge at `https://glance.talos.ricjuh.com/`
(Listener `glance` + HTTPRoute `glance` + `glance-cert`, added live 2026-12-24;
resolves via the `*.talos.ricjuh.com` split-DNS wildcard, so LAN and NetBird
clients reach it without extra DNS records).
Alternatively run `kubectl -n glance port-forward svc/glance 8080:80` and open
`http://localhost:8080`.

Edit `apps/glance/config.yaml`, run `kustomize build apps/glance`, then merge
to `main`. Argo CD syncs the generated ConfigMap and rolls out a new Glance
pod when the config changes. See [Glance's config docs](https://github.com/glanceapp/glance/blob/main/docs/configuration.md)
for more widgets. If a widget needs a token later, start from an `ExternalSecret`
placeholder (see above), not a value in `config.yaml`.

## Cilium

Cilium is the existing Talos CNI; kube-proxy stays enabled. Follow the
[Cilium runbook](deploy/cilium/README.md) for Omni bootstrap, safe adoption,
upgrades and decommissioning. The root creates the child Application but
does not sync Cilium's workloads automatically.

## Verification

Run the local checks with Kustomize 5.8.3 and Helm 4.3.3 (the versions bundled
with this Argo CD pin). Older Kustomize versions may require Helm 3.

```bash
kustomize build apps/
kustomize build --enable-helm deploy/argocd/
kustomize build --enable-helm deploy/external-secrets/
kustomize build deploy/gateway-api/
kustomize build --enable-helm deploy/cert-manager/
kustomize build --enable-helm deploy/traefik/
kustomize build deploy/homelab-edge/
kustomize build --enable-helm deploy/cilium/
kustomize build apps/glance/
bash -n bootstrap/install-argocd.sh
```

After bootstrap:

```bash
kubectl -n argocd get applications          # Cilium syncs only after manual adoption
kubectl -n external-secrets get pods        # ESO running
kubectl -n glance get pods,svc              # Glance Running
curl -sI http://<node-ip>:30081            # Glance reachable
```

## Edge (Gateway API)

The edge is the Gateway API, not the Kubernetes Ingress: Traefik (chart
43.2.0, Proxy v3.8.1) runs with only the Gateway API + CRD providers enabled
and serves the `traefik/homelab-edge` Gateway. `deploy/homelab-edge` carries
the explicit `GatewayClass homelab-traefik`, the Gateway with HTTPS:443
listeners (`traefik-talos`, host `traefik.talos.ricjuh.com` — and `glance`,
host `glance.talos.ricjuh.com`, cert `glance-cert`, both in namespace
`traefik`), the `homelab-letsencrypt` ClusterIssuer (Let's
Encrypt DNS-01 via Cloudflare) and the matching Certificates. The other hosts
(the `*.lab.ricjuh.com` routes plus `nginx.ricjuh.com`) are still served by
the k3s cluster until their workloads migrate; the two clusters stay strictly
separate — the Talos edge carries only `*.talos.ricjuh.com` hosts.

The Traefik dashboard is reachable through the Gateway at
`https://traefik.talos.ricjuh.com/dashboard/` and is **intentionally
unauthenticated**: the basicAuth middleware `traefik/dashboard-auth` (and its
`traefik/dashboard-users` secret) was removed from the `traefik-talos` route
on 2026-12-24 — the host is internal-only, LAN-reachable via the 192.168.4.10
VIP, and must never be exposed publicly. If the exposure changes, re-add the
basicAuth middleware on the route and recreate the `traefik/dashboard-users`
secret (bcrypt htpasswd, live-only — never in git).

The bare root `https://traefik.talos.ricjuh.com/` 302-redirects to
`/dashboard/` via the `traefik/root-redirect-dashboard` Middleware (a catch-all
`PathPrefix /` rule with a dummy `api@internal` backendRef, added live on
2026-12-24 — out of band like the rest of the edge objects).

**LoadBalancer:** the `traefik` Service is `LoadBalancer`. A live
`CiliumLoadBalancerIPPool` (192.168.0.120/32) plus L2 announcement
(`enable-l2-announcements` in `kube-system/cilium-config`, applied out of band
with the Cilium config that came from the old repo) make the VIP
LAN-reachable.

**Held routes:** only `routes/traefik.yaml` is active. The other six routes
(grafana, nginx, nginx-public, forgejo, forgejo-public, headlamp) are in the
reviewed bundle (kanban t_ba9e8f59) and land in `deploy/homelab-edge/routes/`
only once their backend namespaces exist here. Forgejo additionally waits for
the database migration; Headlamp until it is restored with a Deployment.

**Edge secrets (live only, never in git):**
- `cert-manager/cloudflare-api-token-secret` — key `api-token`, a Cloudflare
  token scoped to DNS edit + zone read for `ricjuh.com` (the issuer uses it).

## Follow-ups (out of scope here)

- **Cilium** is the running CNI (installed from the old repo). The LB pool +
  L2 announcement were applied out of band; optionally adopt Cilium under this
  repo's management.
- Candidate workloads to migrate to this cluster: review the Docker hosts
  (Unraid `192.168.0.101`, HP Docker `192.168.0.105`).
- Migrate the six held app backends (grafana, nginx, forgejo, headlamp) and
  then activate their routes; cutover of DNS/tunnel origin is a separate step.
