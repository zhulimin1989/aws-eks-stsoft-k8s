// Creates only the missing nprod key. The generated value is never printed or written into Git.
const { spawnSync } = require('node:child_process');
const { randomBytes } = require('node:crypto');
const fs = require('node:fs');
const config = process.argv[2];
if (!config || !fs.existsSync(config)) throw Error('Explicit nprod kubeconfig required');
function kube(args, input) {
  const p = spawnSync('kubectl', ['--kubeconfig='+config, ...args], { input, encoding: 'utf8', windowsHide: true });
  if (p.status) throw Error('Kubernetes operation failed; credentials suppressed');
  return p.stdout.trim();
}
const namespace = 'raytone-nprod', name = 'codesphere-ops-user-api-enterprise-subject';
const server = kube(['config', 'view', '--minify', '-o', 'jsonpath={.clusters[0].cluster.server}']);
if (!server.includes('6F2C29307DEAB396ABB957BB7302A419.gr7.cn-north-1.eks.amazonaws.com.cn')) throw Error('Unexpected cluster');
if (kube(['-n', namespace, 'get', 'secret', name, '--ignore-not-found', '-o', 'jsonpath={.metadata.name}'])) {
  console.log(JSON.stringify({ name, exists: true, rotated: false }));
} else {
  const secret = { apiVersion: 'v1', kind: 'Secret', metadata: { name, namespace,
    labels: { 'app.kubernetes.io/part-of': 'enterprise-admin-test-enablement' } }, type: 'Opaque',
    stringData: { ENTERPRISE_USCC_HMAC_KEY: randomBytes(32).toString('hex') } };
  kube(['create', '-f', '-'], JSON.stringify(secret));
  console.log(JSON.stringify({ name, created: true, rotated: false, secretValuePrinted: false }));
}
