'use strict';

const fs = require('node:fs');
const path = require('node:path');
const {gate,apiRoot,apiRequire} = require('./billing-source.cjs');
const fail = code => { throw new gate.MigrationGateError(code); };
const digest = value => gate.hash(JSON.stringify(value));
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const validHash = value => /^[a-f0-9]{64}$/.test(value || '');

/** 历史证据只证明指定库已经执行的字节，不授予新迁移或环境业务代码回流权限。 */
function readEvidence(entry, root) {
  const expected = entry.provenance.evidenceSha256;
  if (!validHash(expected)) fail('DELIVERY_HISTORY_EVIDENCE_INVALID');
  const file = path.join(root, 'evidence', expected + '.json');
  if (!fs.existsSync(file) || !fs.lstatSync(file).isFile() || fs.lstatSync(file).isSymbolicLink()) fail('DELIVERY_HISTORY_EVIDENCE_MISSING');
  const bytes = fs.readFileSync(file);
  if (gate.hash(bytes) !== expected) fail('DELIVERY_HISTORY_EVIDENCE_CHANGED');
  let evidence;
  try { evidence = JSON.parse(bytes); } catch { fail('DELIVERY_HISTORY_EVIDENCE_INVALID'); }
  if (evidence.version !== 1 || evidence.purpose !== 'applied-history-only'
      || evidence.name !== entry.name || evidence.sha256 !== entry.sha256
      || !same(evidence.source, entry.source) || !Array.isArray(evidence.targets) || !evidence.targets.length
      || typeof evidence.reviewReference !== 'string' || !evidence.reviewReference.trim()) fail('DELIVERY_HISTORY_EVIDENCE_INVALID');
  const targets = new Set();
  for (const record of evidence.targets) {
    const target = record.target;
    if (!/^[a-z0-9-]+$/.test(record.profileId || '') || !target || !validHash(target.endpointSha256)
        || !target.database || !/^\d{6}$/.test(target.serverVersionNum || '') || !record.migrationRole
        || record.readOnly !== 'on' || record.isolation !== 'repeatable read'
        || !Number.isFinite(Date.parse(record.capturedAt)) || !Number.isFinite(Date.parse(record.finishedAt))
        || !Array.isArray(record.baselineHistory) || digest(record.baselineHistory) !== record.baselineHistorySha256) fail('DELIVERY_HISTORY_EVIDENCE_INVALID');
    if (Date.parse(record.finishedAt) > Date.parse(record.capturedAt)) fail('DELIVERY_HISTORY_EVIDENCE_INVALID');
    const identity = JSON.stringify([record.profileId, target.endpointSha256, target.database, target.serverVersionNum]);
    if (targets.has(identity)) fail('DELIVERY_HISTORY_EVIDENCE_INVALID');
    targets.add(identity);
    let previous = '';
    for (const row of record.baselineHistory) {
      if (!/^\d{14}_[a-zA-Z0-9_]+$/.test(row.name || '') || !validHash(row.sha256)
          || row.name <= previous) fail('DELIVERY_HISTORY_EVIDENCE_INVALID');
      previous = row.name;
    }
    if (!record.baselineHistory.some(row => row.name === entry.name && row.sha256 === entry.sha256)) fail('DELIVERY_HISTORY_EVIDENCE_INVALID');
  }
  return evidence;
}

/** 原成功历史保持不变；合法向前迁移可增加成功记录，但必须另行生成并评审完整计划。 */
function verifyEvidence(entry, evidence, recipe, canonical, actualRole) {
  if (entry.appliedHistoryEvidenceSha256 !== entry.provenance?.evidenceSha256) fail('DELIVERY_HISTORY_EVIDENCE_CHANGED');
  const record = evidence.targets.find(row => row.profileId === recipe.profileId
    && ['endpointSha256', 'database', 'serverVersionNum'].every(field => row.target[field] === recipe.target[field]));
  if (!record) fail('DELIVERY_HISTORY_EVIDENCE_TARGET_MISMATCH');
  if (actualRole !== undefined && record.migrationRole !== actualRole) fail('DELIVERY_HISTORY_EVIDENCE_ROLE_MISMATCH');
  const applied = new Map();
  for (const row of recipe.appliedHistory) {
    if (applied.has(row.name)) fail('DELIVERY_HISTORY_EVIDENCE_HISTORY_MISMATCH');
    applied.set(row.name, row.sha256);
  }
  const baseline = new Map(record.baselineHistory.map(row => [row.name, row.sha256]));
  for (const [name, sha256] of baseline) {
    if (applied.get(name) !== sha256) fail('DELIVERY_HISTORY_EVIDENCE_HISTORY_MISMATCH');
  }
  const forward = new Map(canonical.migrations.map(row => [row.name, row.sha256]));
  for (const [name, sha256] of applied) {
    if (!baseline.has(name) && forward.get(name) !== sha256) fail('DELIVERY_HISTORY_EVIDENCE_HISTORY_MISMATCH');
  }
  return record;
}

module.exports = { readEvidence, verifyEvidence };
