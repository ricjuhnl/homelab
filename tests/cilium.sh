#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
script=./bootstrap/cilium.sh

if [[ ! -x $script ]]; then
  echo 'Missing executable Cilium lifecycle script' >&2
  exit 1
fi

# The real kubectl rejects this context before contacting any API server.
if output=$($script --context wrong-cluster preflight 2>&1) || [[ $output != *'requires the ricjuh-talos-homelab context'* ]]; then
  echo "Wrong context was not rejected by the lifecycle script: $output" >&2
  exit 1
fi
if output=$($script --context ricjuh-talos-homelab uninstall 2>&1) || [[ $output != *'requires --cluster-retired'* ]]; then
  echo "Uninstall did not require a decommission acknowledgment: $output" >&2
  exit 1
fi

# Compare the real renders without exposing bootstrap-generated private keys.
python3 tests/cilium-render.py
