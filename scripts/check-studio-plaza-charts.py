#!/usr/bin/env python3
"""渲染三套 SaaS Chart，校验 Plaza 公开地址、服务地址和凭据引用；不输出 Secret 内容。"""
import argparse
import json
from pathlib import Path
import subprocess
import yaml

ROOT = Path(__file__).resolve().parents[1]
ENVIRONMENTS = {
    'nprod-aws-beijing': 'http://43.196.147.233:8091',
    'uat-aliyun-shanghai': 'http://47.117.160.186:8091',
    'uat-aws-hongkong': 'https://plaza.codesphere.run',
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--helm', default='helm')
    args = parser.parse_args()
    for env, public_base in ENVIRONMENTS.items():
        for app in ('raytone-studio-web', 'raytone-studio-api', 'skill-plaza'):
            result = subprocess.run([args.helm, 'template', app, str(ROOT / env / app),
                                     '--set', 'enabled=true', '--set', 'image.tag=validation',
                                     '--set', 'cluster.domain=codesphere.run'],
                                    capture_output=True, text=True)
            if result.returncode:
                raise RuntimeError(f'{env}/{app}: Helm render failed')
            docs = [d for d in yaml.safe_load_all(result.stdout) if d]
            deployment = next(d for d in docs if d['kind'] == 'Deployment')
            spec = deployment['spec']['template']['spec']
            container = spec['containers'][0]
            if app == 'raytone-studio-web':
                config = next(d for d in docs if d['kind'] == 'ConfigMap')
                runtime = config['data']['runtime-config.js'].strip()
                values = json.loads(runtime.removeprefix('window.__CODESPHERE_CONFIG__ = ').removesuffix(';'))
                assert values == {'plazaBaseUrl': public_base}
                mounts = container['volumeMounts']
                mount = next(v for v in mounts if v['mountPath'] == '/usr/share/nginx/html/runtime-config.js')
                volume = next(v for v in spec['volumes'] if v['name'] == mount['name'])
                assert volume['configMap']['name'] == config['metadata']['name']
                assert mount['subPath'] in config['data']
                assert 'location = /runtime-config.js' in config['data']['default.conf.template']
                assert 'Cache-Control "no-store"' in config['data']['default.conf.template']
                assert 'checksum/nginx' in deployment['spec']['template']['metadata']['annotations']
            else:
                expected = ({'PLAZA_PARTNER_KEY': 'partner-key', 'PLAZA_WORKSPACE_KEY': 'workspace-key'}
                            if app == 'raytone-studio-api'
                            else {'PARTNER_API_KEYS': 'partner-api-keys', 'WORKSPACE_API_KEY': 'workspace-key'})
                for key, secret_key in expected.items():
                    value = next(v for v in container['env'] if v['name'] == key)
                    ref = value['valueFrom']['secretKeyRef']
                    assert ref == {'name': 'raytone-studio-plaza', 'key': secret_key}
                if app == 'raytone-studio-api':
                    config = next(d for d in docs if d['kind'] == 'ConfigMap')
                    assert config['data']['PLAZA_API_URL'] == 'http://skill-plaza'
            print(f'{env}/{app}: OK')


if __name__ == '__main__':
    main()
