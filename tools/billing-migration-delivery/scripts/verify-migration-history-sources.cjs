#!/usr/bin/env node
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const {gate,apiRoot,apiRequire} = require('./billing-source.cjs');
const historyEvidence = require('./billing-applied-history-evidence.cjs');
const root = path.join(__dirname, '../history');
process.chdir(path.resolve(apiRoot,'../..'));
const entries = JSON.parse(fs.readFileSync(path.join(root, 'catalog.json'), 'utf8'));
const files = new Set();
const blocked = [];
const evidenceFiles = new Set();
for (const entry of entries) {
  if (!/^\d{14}_[a-zA-Z0-9_]+$/.test(entry.name) || !/^[a-f0-9]{64}$/.test(entry.sha256)
      || !/^[a-f0-9]{40}$/.test(entry.source.commit) || entry.source.purpose !== 'applied-history-only'
      || entry.source.path !== `apps/api/prisma/migrations/${entry.name}/migration.sql`) throw Error('invalid archive catalog');
  const provenance = entry.provenance;
  if (provenance?.status === 'verified-applied-history') {
    historyEvidence.readEvidence(entry, root);
    evidenceFiles.add(provenance.evidenceSha256 + '.json');
  } else if (provenance?.status === 'blocked' && provenance.reason) blocked.push(entry.name);
  else if (provenance?.status !== 'verified-functional-lineage'
      || !/^refs\/remotes\/origin\/(feature|feat|fix|codex)\//.test(provenance.ref || '')
      || !/^[a-f0-9]{40}$/.test(provenance.tip || '')) throw Error('functional source evidence missing');
  const file = path.join(root, entry.sha256 + '.sql');
  if (fs.lstatSync(file).isSymbolicLink() || gate.hash(fs.readFileSync(file)) !== entry.sha256) throw Error('archive bytes changed');
  if (process.argv.includes('--git')) {
    if (gate.hash(execFileSync('git', ['show', `${entry.source.commit}:${entry.source.path}`])) !== entry.sha256) throw Error('original source changed');
    if (provenance.status === 'verified-functional-lineage') {
      if (execFileSync('git', ['show', '-s', '--format=%P', entry.source.commit], {encoding:'utf8'}).trim().split(' ').length !== 1) throw Error('original source changed');
      execFileSync('git', ['merge-base', '--is-ancestor', entry.source.commit, provenance.tip]);
    }
  }
  files.add(entry.sha256 + '.sql');
}
if (fs.readdirSync(root).filter(file => file.endsWith('.sql')).some(file => !files.has(file))) throw Error('unlisted SQL archive');
if (fs.existsSync(path.join(root, 'evidence')) && fs.readdirSync(path.join(root, 'evidence')).some(file => !evidenceFiles.has(file))) throw Error('unlisted history evidence');
console.log(JSON.stringify({status:'PASS',archivedVersions:entries.length,originalGitBytes:process.argv.includes('--git'),deliveryEligibility:blocked.length?'BLOCKED':evidenceFiles.size?'TARGET_SCOPED':'ELIGIBLE',blockedArchives:blocked,appliedHistoryEvidence:evidenceFiles.size}));
