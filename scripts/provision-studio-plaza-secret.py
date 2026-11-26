#!/usr/bin/env python3
"""初始化 Studio ↔ Plaza 共用 Secret；默认只检查，--apply 才创建，不轮换已有 key。"""
import argparse
import base64
import json
import secrets
import subprocess

SECRET_NAME = 'raytone-studio-plaza'
LABEL = 'raytone-studio'


def decode_data(secret):
    return {k: base64.b64decode(v).decode() for k, v in secret.get('data', {}).items()}


def partner_entries(value):
    entries = []
    for pair in value.split(','):
        if pair.strip():
            key, _, label = pair.strip().partition(':')
            entries.append((key.strip(), label.strip() or key.strip()))
    return entries


def build_data(plaza, studio, existing):
    if existing is not None:
        for key in ('partner-key', 'partner-api-keys', 'workspace-key'):
            if not existing.get(key):
                raise ValueError(f'已有共用 Secret 缺少 {key}，请人工核对；不会覆盖')
        if (existing['partner-key'], LABEL) not in partner_entries(existing['partner-api-keys']):
            raise ValueError('已有共用 Secret 的 partner 映射不一致；不会覆盖')
        return existing

    entries = partner_entries(plaza.get('PARTNER_API_KEYS', ''))
    labelled = {key for key, label in entries if label == LABEL}
    studio_partner = studio.get('PLAZA_PARTNER_KEY', '')
    if len(labelled) > 1 or (studio_partner and labelled and studio_partner not in labelled):
        raise ValueError('Studio 与 Plaza 已有 partner key 不一致，请先核对')
    partner = studio_partner or next(iter(labelled), '') or secrets.token_urlsafe(32)
    # 已有合作方条目全部保留；同 key 的 label 不应被悄悄改写。
    if any(key == partner and label != LABEL for key, label in entries):
        raise ValueError('Studio 的 partner key 已属于其他合作方，请先核对')
    if (partner, LABEL) not in entries:
        entries.append((partner, LABEL))
    plaza_workspace = plaza.get('WORKSPACE_API_KEY', '')
    studio_workspace = studio.get('PLAZA_WORKSPACE_KEY', '')
    if plaza_workspace and studio_workspace and plaza_workspace != studio_workspace:
        raise ValueError('Studio 与 Plaza 已有 workspace key 不一致，请先核对')
    workspace = plaza_workspace or studio_workspace or secrets.token_urlsafe(32)
    return {
        'partner-key': partner,
        'partner-api-keys': ','.join(f'{key}:{label}' for key, label in entries),
        'workspace-key': workspace,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--context', required=True, help='显式 Kubernetes context')
    parser.add_argument('--namespace', required=True, help='目标 SaaS namespace')
    parser.add_argument('--apply', action='store_true', help='创建缺失的 Secret；不修改 Deployment')
    args = parser.parse_args()
    cmd = ['kubectl', '--context', args.context, '--namespace', args.namespace,
           '--request-timeout=15s']

    def read_secret(name):
        result = subprocess.run(cmd + ['get', 'secret', name, '--ignore-not-found', '-o', 'json'],
                                text=True, capture_output=True, timeout=25)
        if result.returncode:
            raise RuntimeError(f'无法读取 Secret {name}，请检查 context、权限和网络')
        return decode_data(json.loads(result.stdout)) if result.stdout.strip() else None

    existing = read_secret(SECRET_NAME)
    # 只读目标服务的 Secret；不输出其值，也不把已有数据库等无关字段复制进新 Secret。
    plaza = read_secret('skill-plaza-secret') if existing is None else {}
    studio = read_secret('raytone-studio-api-secret') if existing is None else {}
    if existing is None and (plaza is None or studio is None):
        raise ValueError('目标 namespace 缺少 Plaza 或 Studio 原有 Secret，请确认环境')
    data = build_data(plaza or {}, studio or {}, existing)
    if existing is not None:
        print(f'{args.namespace}/{SECRET_NAME} 已存在且映射有效，未修改')
        return
    if not args.apply:
        print(f'检查通过：可创建 {args.namespace}/{SECRET_NAME}，使用 --apply 执行；未输出凭据')
        return
    manifest = {
        'apiVersion': 'v1', 'kind': 'Secret', 'type': 'Opaque',
        'metadata': {'name': SECRET_NAME, 'namespace': args.namespace},
        'stringData': data,
    }
    # create 而不是 apply：并发初始化时拒绝覆盖，且不留下 last-applied 明文副本。
    result = subprocess.run(cmd + ['create', '-f', '-'], input=json.dumps(manifest),
                            capture_output=True, text=True, timeout=25)
    if result.returncode:
        raise RuntimeError('Secret 创建失败；不会覆盖。请重新检查资源是否已存在及权限')
    print(f'已创建 {args.namespace}/{SECRET_NAME}；未修改 Deployment，未输出凭据')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
        raise SystemExit(str(error)) from None
