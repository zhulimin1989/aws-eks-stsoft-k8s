// Inspect or create one dedicated production USCC HMAC key. Values are never printed or written into Git.
const { spawnSync } = require('node:child_process');
const { randomBytes } = require('node:crypto');
const fs = require('node:fs');

const targets = {
  'prod-aliyun-beijing': {
    namespace: 'raytone-prod-aliyun-beijing',
    server: 'https://47.95.253.6:6443',
  },
};
const name = 'codesphere-ops-user-api-enterprise-subject';

function kube(config, args, input) {
  const result = spawnSync('kubectl', [`--kubeconfig=${config}`, ...args], {
    input,
    encoding: 'utf8',
    windowsHide: true,
  });
  if (result.error || result.status !== 0) {
    throw new Error('Kubernetes operation failed; output suppressed');
  }
  return result.stdout.trim();
}

function main() {
  const [mode, environment, config] = process.argv.slice(2);
  const target = targets[environment];
  if (!['inspect', 'create'].includes(mode) || !target || !config || !fs.existsSync(config)) {
    throw new Error(
      'Usage: node scripts/provision-prod-enterprise-subject-key.cjs <inspect|create> prod-aliyun-beijing <kubeconfig>',
    );
  }

  const server = kube(config, [
    'config',
    'view',
    '--minify',
    '-o',
    'jsonpath={.clusters[0].cluster.server}',
  ]);
  const namespace = kube(config, [
    'config',
    'view',
    '--minify',
    '-o',
    'jsonpath={.contexts[0].context.namespace}',
  ]);
  if (server !== target.server || namespace !== target.namespace) {
    throw new Error('Unexpected production cluster or namespace');
  }

  const current = kube(config, [
    '-n',
    target.namespace,
    'get',
    'secret',
    name,
    '--ignore-not-found',
    '-o',
    'json',
  ]);
  if (current) {
    const encoded = JSON.parse(current).data?.ENTERPRISE_USCC_HMAC_KEY;
    const value = encoded ? Buffer.from(encoded, 'base64').toString('utf8') : '';
    if (!/^[0-9a-f]{64}$/i.test(value)) {
      throw new Error('Existing enterprise subject key is missing or invalid; rotation refused');
    }
    console.log(
      JSON.stringify({
        environment,
        namespace: target.namespace,
        name,
        exists: true,
        valid: true,
        rotated: false,
      }),
    );
    return;
  }

  if (mode === 'inspect') {
    console.log(
      JSON.stringify({
        environment,
        namespace: target.namespace,
        name,
        exists: false,
        created: false,
        rotated: false,
      }),
    );
    return;
  }

  const secret = {
    apiVersion: 'v1',
    kind: 'Secret',
    metadata: {
      name,
      namespace: target.namespace,
      labels: { 'app.kubernetes.io/part-of': 'enterprise-admin-prod-enablement' },
    },
    type: 'Opaque',
    stringData: { ENTERPRISE_USCC_HMAC_KEY: randomBytes(32).toString('hex') },
  };
  kube(config, ['create', '-f', '-'], JSON.stringify(secret));
  console.log(
    JSON.stringify({
      environment,
      namespace: target.namespace,
      name,
      created: true,
      valid: true,
      rotated: false,
      secretValuePrinted: false,
    }),
  );
}

try {
  main();
} catch (error) {
  console.error(
    error instanceof Error
      ? error.message
      : 'Production enterprise subject key provisioning rejected',
  );
  process.exitCode = 1;
}
