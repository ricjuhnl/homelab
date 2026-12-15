# homelab — GitOps for the `talos-homelab` cluster

Deployment repo for the single-node Talos cluster (`talos-homelab`, Omni
eu-central-2). Stack: **Argo CD** (GitOps) + **Helm** (charts) + **Kustomize**
(composition) + **External Secrets Operator** (secrets, provider-agnostic).

## Layout

```
apps/                     # app-of-apps: ONE ArgoCD Application per workload
  kustomization.yaml      #   lists the Applications (consumed by the root app)
  argocd.yaml             #   Argo CD itself (Helm)
  external-secrets.yaml   #   ESO core (Helm, no provider yet)
  glance.yaml             #   Glance dashboard (Kustomize)
  glance/                 #   Glance workload manifests and dashboard config
bootstrap/
  root-app.yaml           # the single "root" Application (app-of-apps entry)
  install-argocd.sh       # one-time Argo CD install + root app apply
deploy/
  external-secrets/
    examples/             # provider templates (vault / bitwarden) — not synced
```

**Pattern (app-of-apps).** One `Application` per workload lives in `apps/`. A
single `root` `Application` (created once at bootstrap) points at `apps/` and
materialises every child listed in `apps/kustomization.yaml`.
Helm charts are consumed as Helm sources (`apps/argocd.yaml`,
`apps/external-secrets.yaml`); plain workloads are Kustomize directories
(`apps/glance`).

## Quick start (first time only)

From a machine with `kubectl`/`helm` pointed at the Talos cluster:

```bash
export KUBECONFIG=/path/to/talos.kubeconfig
./bootstrap/install-argocd.sh
```

This installs Argo CD and applies the `root` Application. In **Settings →
Repositories**, register `https://github.com/ricjuhnl/homelab.git` using a
dedicated GitHub token scoped to this repo with **Contents: read-only**. Do not
reuse a maintainer's write token or commit the repository credentials.

Once Argo CD can read the repo, `root` tracks `main`, renders `apps/`, and
automatically syncs the child Applications. The root and children have prune
and self-heal enabled. Treat write access to `main` as cluster-admin access:
restrict it to trusted operators and review changes before merging.

## Argo CD access

- **URL:** `https://<node-ip>:30443` from the trusted LAN only; don't expose
  the NodePort to the internet. Alternatively run
  `kubectl -n argocd port-forward svc/argocd-server 8080:443` and open
  `https://localhost:8080`. Verify the certificate before sending credentials.
- **User:** `admin`
- **Initial password** (auto-generated, not in git):
  ```bash
  kubectl -n argocd get secret argocd-initial-admin-secret \
    -o jsonpath='{.data.password}' | base64 -d
  ```
  Change the password after first login, then delete `argocd-initial-admin-secret`.

> Argo CD manages its own release (`apps/argocd.yaml`). A bad change can't be
> self-healed through the UI — roll back the commit or `helm rollback argocd`
> from a node with kubectl access.

## Add the next app

1. `mkdir apps/<app>` and put Kustomize manifests there (a
   `kustomization.yaml` + your resources). For a Helm chart, skip this and go to
   the Application.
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
       path: apps/<app>            # Kustomize source
       # or for a Helm chart:
       # repoURL: https://<chart-repo>
       # chart: <name>
       # targetRevision: <version>
       # helm: { releaseName: <app>, values: | ... }
     destination:
       server: https://kubernetes.default.svc
       namespace: <app>
     syncPolicy:
       automated: { prune: true, selfHeal: true }
       syncOptions: [CreateNamespace=true]
   ```
3. Add `<app>.yaml` to `resources` in `apps/kustomization.yaml`.
4. Run `kustomize build apps/` and, for Kustomize workloads,
   `kustomize build apps/<app>`. Merge to `main` to let Argo CD reconcile it.

## Secrets (ESO, provider-agnostic)

ESO core is installed with **no provider** — Bitwarden vs Vault is still open.
The Vault and Bitwarden placeholders in `deploy/external-secrets/examples/`
are not synced. After choosing a provider, configure its store, provision any
bootstrap credentials out of band, and wire non-secret `ExternalSecret`
manifests into the owning app. Keep kubeconfigs, tokens, and raw Kubernetes
Secrets out of Git. `.gitignore` covers common local filenames, but does not
inspect file contents or protect already tracked files.

## Glance

Dashboard at `http://<node-ip>:30081` on the trusted LAN only (no login or TLS).
Alternatively run `kubectl -n glance port-forward svc/glance 8080:80` and open
`http://localhost:8080`.

Edit `apps/glance/config.yaml`, run `kustomize build apps/glance`, then merge
to `main`. Argo CD syncs the generated ConfigMap and rolls out a new Glance
pod when the config changes. See [Glance's config docs](https://github.com/glanceapp/glance/blob/main/docs/configuration.md)
for more widgets. If a widget needs a token later, start from an `ExternalSecret`
placeholder (see above), not a value in `config.yaml`.

## Verification

```bash
kubectl -n argocd get applications          # all Healthy / Synced
kubectl -n external-secrets get pods        # ESO running
kubectl -n glance get pods,svc              # Glance Running
curl -sI http://<node-ip>:30081            # Glance reachable
```

## Follow-ups (out of scope here)

- **Cilium** is the running CNI (installed from the old repo). Optionally adopt
  it under this repo's management; left untouched here.
- Candidate workloads to migrate to this cluster: review the Docker hosts
  (Unraid `192.168.0.101`, HP Docker `192.168.0.105`).
- Argo CD / Glance are exposed via NodePort; add an ingress + cert-manager for
  named hosts / TLS when needed.
