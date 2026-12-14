# External Secrets Operator — secret provider onboarding
#
# The operator core is installed by `apps/external-secrets.yaml` with NO
# provider configured. This is deliberate: the provider (Bitwarden vs Vault)
# is still a decision. Once it's made:
#
#   1. Pick the matching example in `examples/` and adapt it.
#   2. Create the credential Secret it references — by hand
#        (`kubectl -n external-secrets create secret ...`) or, once a provider
#        is live, via ESO itself. Never commit real credentials to this repo.
#   3. Put the resulting SecretStore + ExternalSecret manifests in a synced
#        location (e.g. a new `deploy/secrets/` with its own Application in
#        `apps/`) so they are GitOps-managed from then on.
#
# Rule: the repo may contain the *shape* of secret references, never the
# secret *values*.
