const { test } = require('node:test');
const assert = require('node:assert/strict');
const { generateKeyPairSync, privateDecrypt, constants } = require('node:crypto');
const { bootstrap } = require('../prod-aliyun-beijing/codesphere-ops-user-api/files/cloud-bot-secret-bootstrap.cjs');
const {publicKey, privateKey} = generateKeyPairSync('rsa', {modulusLength: 3072});
const name = 'raytone-cloud-bot-production-sso';
const secret = 'x'.repeat(64);
const body = value => ({metadata: {name, namespace:'prod'}, immutable: true, data: {'client.secret': Buffer.from(value).toString('base64')}});
const response = (status, value) => ({status, ok:status>=200 && status<300, json:async()=>value});
const decrypt = result => privateDecrypt({key: privateKey, padding: constants.RSA_PKCS1_OAEP_PADDING, oaepHash:'sha256'},Buffer.from(result.encryptedClientSecret,'base64')).toString();
for (const mode of ['create','existing','race']) test(mode, async () => {
  let stored = mode === 'existing' ? body(secret) : null;
  let posts = 0;
  const fetchImpl = async (url, options) => {
    assert.equal(options.headers.authorization, 'Bearer token');
    if (options.method === 'POST') {
      posts++;
      const request = JSON.parse(options.body);
      assert.equal(request.immutable, true);
      assert.equal(request.metadata.name, name);
      stored = body(mode === 'race' ? secret : request.stringData['client.secret']);
      return response(mode === 'race' ? 409 : 201);
    }
    assert.ok(url.endsWith('/'+name));
    return stored ? response(200,stored) : response(404);
  };
  const result = await bootstrap({base:'https://k8s',namespace:'prod',token:'token',publicKey,fetchImpl});
  const decoded = decrypt(result);
  assert.match(decoded,/^[A-Za-z0-9_-]{64}$/);
  assert.equal(posts,mode === 'existing' ? 0 : 1);
  assert.equal(result.rotated,false);
  assert.ok(!JSON.stringify(result).includes(decoded));
  if (mode !== 'create') assert.equal(decoded,secret);
});
test('permission denial fails without creation',async()=> {
  await assert.rejects(bootstrap({base:'https://k8s',namespace:'prod',token:'token',publicKey,fetchImpl:async()=>response(403)}),/HTTP 403/);
});
test('invalid existing secret is never replaced',async()=> {
  await assert.rejects(bootstrap({base:'https://k8s',namespace:'prod',token:'token',publicKey,fetchImpl:async()=>response(200,body('invalid'))}),/rotation refused/);
});
