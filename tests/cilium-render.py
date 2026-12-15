import json
import subprocess
import sys

import yaml


def render(*args):
    docs = yaml.safe_load_all(subprocess.check_output(args, text=True))
    return {(d['kind'], d['metadata']['name']): d for d in docs if d}


managed = render('kustomize', 'build', '--enable-helm', 'deploy/cilium')
bootstrap = render('bootstrap/cilium.sh', 'install')
assert set(bootstrap) - set(managed) == {
    ('Secret', 'cilium-ca'), ('Secret', 'hubble-server-certs'), ('Namespace', 'cilium-secrets')
}
assert not any(kind in {'Secret', 'Namespace', 'CustomResourceDefinition'} for kind, _ in managed)
# Match Omni's one-line Envoy JSON byte-for-byte, without Helm's trailing LF.
envoy_key = 'ConfigMap', 'cilium-envoy-config'
envoy_data = 'bootstrap-config.json'
assert bootstrap[envoy_key]['data'][envoy_data] == managed[envoy_key]['data'][envoy_data] + '\n'
json.loads(managed[envoy_key]['data'][envoy_data])
bootstrap[envoy_key]['data'][envoy_data] = managed[envoy_key]['data'][envoy_data]
assert {key: bootstrap[key] for key in managed} == managed
config = managed['ConfigMap', 'cilium-config']['data']
assert config['ipam'] == 'kubernetes'
assert config['kube-proxy-replacement'] == 'false'
agent = managed['DaemonSet', 'cilium']['spec']['template']['spec']
operator = managed['Deployment', 'cilium-operator']['spec']['template']['spec']
envoy = managed['DaemonSet', 'cilium-envoy']['spec']['template']['spec']
for pod in (agent, operator, envoy):
    assert any(
        t['operator'] == 'Exists'
        and t.get('key', '') in ('', 'node-role.kubernetes.io/control-plane')
        and t.get('effect', '') in ('', 'NoSchedule')
        for t in pod['tolerations']
    )
assert not any(c['name'] == 'mount-cgroup' for c in agent['initContainers'])
for container in agent['initContainers'] + agent['containers']:
    assert 'SYS_MODULE' not in container.get('securityContext', {}).get('capabilities', {}).get('add', [])
apps = render('kustomize', 'build', 'apps')
app = apps['Application', 'cilium']
assert not app['metadata'].get('finalizers')
assert not app['spec']['syncPolicy'].get('automated')
assert {'Prune=false', 'Delete=false', 'ServerSideApply=true'} <= set(app['spec']['syncPolicy']['syncOptions'])
if len(sys.argv) > 1:
    with open(sys.argv[1]) as live:
        assert config == json.load(live)['data'], 'Live cilium-config data differs'
if len(sys.argv) > 2:
    with open(sys.argv[2]) as original:
        legacy = {(d['kind'], d['metadata']['name']): d for d in yaml.safe_load_all(original) if d}
    assert set(legacy) == set(bootstrap)
    assert legacy[envoy_key]['data'][envoy_data] == managed[envoy_key]['data'][envoy_data] + '\n'
    legacy[envoy_key]['data'][envoy_data] = managed[envoy_key]['data'][envoy_data]
    assert {key: legacy[key] for key in managed} == managed, 'Legacy non-secret manifests differ'
print(f'Cilium: {len(managed)} GitOps objects and {len(bootstrap)} Omni bootstrap objects verified')
