# External Secrets Operator: provider onboarding

This Kustomization installs only the operator, its CRDs, webhook and certificate
controller. `examples/` is deliberately not in a synced Kustomization.

1. Choose one store template: [Vault](examples/vault.yaml) or
   [Bitwarden Secrets Manager](examples/bitwarden.yaml). Configure provider auth
   and access policy out of band. Do not commit credentials.
2. Name the selected `ClusterSecretStore` `homelab` as shown, and review its
   namespace restrictions before enabling it. Check the store reports `Ready`.
3. Use [the consumer examples](examples/consumers.yaml) as alternatives. Use
   `ExternalSecret` for one workload namespace or `ClusterExternalSecret` for
   explicitly labelled namespaces. Replace remote references for the chosen
   provider. Don't enable both to produce the same Secret in the same namespace.
4. Wire only the completed, non-secret resources into a synced Kustomization
   after ESO is healthy. Check `ExternalSecret` reports `Ready` and that the
   target Secret exists, without dumping its data. To change providers later,
   keep the target name and keys unchanged and update the store and remote refs.