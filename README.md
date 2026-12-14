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
bootstrap/
  root-app.yaml           # the single "root" Application (app-of-apps entry)
  install-argocd.sh       # one-time Argo CD install + root app apply
deploy/
  glance/                 # Glance: Namespace, ConfigMap, Deployment, Service
  external-secrets/
    examples/             # provider templates (vault / bitwarden) — not synced
```

**Pattern (app-of-apps).** One `Application` per workload lives in `apps/`. A
single `root` `Application` (created once at bootstrap) points at `apps/` and
materialises every child. Adding a workload = add a file to `apps/` and commit.
Helm charts are consumed as Helm sources (`apps/argocd.yaml`,
`apps/external-secrets.yaml`); plain workloads are Kustomize directories
(`deploy/glance`).

## Quick start (first time only)

From a machine with `kubectl`/`helm` pointed at the Talos cluster:

```bash
export KUBECONFIG=/path/to/talos.kubeconfig
./bootstrap/install-argocd.sh
```

This installs Argo CD (NodePort UI), applies the `root` Application, and Argo CD
then syncs the rest (ESO, Glance, its own release) from this repo.

Give Argo CD read access to this repo (a GitHub PAT — not committed here):

```bash
argocd repo add https://github.com/ricjuhnl/homelab.git \
  --username ricjuhnl --password "<PAT>" --name github-homelab
```

(or Settings → Repositories in the UI).

## Argo CD access

- **URL:** `http://<node-ip>:30080` — node IP from `kubectl get nodes -o wide`.
  (No ingress on the cluster; quick local alt:
  `kubectl -n argocd port-forward svc/argocd-server 8080:80` → `http://localhost:8080`.)
- **User:** `admin`
- **Initial password** (auto-generated, not in git):
  ```bash
  kubectl -n argocd get secret argocd-admin-password \
    -o jsonpath='{.data.password}' | base64 -d
  ```
  You'll be prompted to set a new password on first login.

> Argo CD manages its own release (`apps/argocd.yaml`). A bad change can't be
> self-healed through the UI — roll back the commit or `helm rollback argocd`
> from a node with kubectl access.

## Add the next app

1. `mkdir deploy/<app>` and put Kustomize manifests there (a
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
       path: deploy/<app>          # Kustomize source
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
4. Commit → the `root` app creates the Application → it syncs automatically.

## Secrets (ESO, provider-agnostic)

ESO core is installed with **no provider** — Bitwarden vs Vault is still open.
When decided: start from `deploy/external-secrets/examples/` (Vault or
Bitwarden), fill in the store, and create the referenced credential Secret by
hand or via ESO. **Never commit real credentials to this repo.** Glance's
optional GitHub token (raises the anonymous API limit) is a good first
`ExternalSecret` to wire up.

## Glance

Dashboard at `http://<node-ip>:30081` (or `kubectl -n glance port-forward
svc/glance 8080:80`). Config is `deploy/glance/configmap.yaml` (`glance.yml`);
edit it and commit — Glance hot-reloads, no restart. See
[Glance's config docs](https://github.com/glanceapp/glance/blob/main/docs/configuration.md)
for every widget type.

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
