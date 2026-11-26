#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { spawn } = require('node:child_process');
const {gate,apiRoot,apiRequire} = require('./billing-source.cjs');
const deliveryTools = require('./billing-migration-delivery.cjs');

async function main() {
  const mode = process.argv[2] || 'check';
  if (!['inspect', 'draft', 'check', 'deploy', 'bootstrap-test'].includes(mode) || process.argv.length > 3) throw new gate.MigrationGateError('MIGRATION_COMMAND_INVALID');
  const dsn = process.env.BILLING_DATABASE_URL;
  if (!dsn) throw new gate.MigrationGateError('BILLING_DATABASE_URL_REQUIRED');
  const url = new URL(dsn);
  if (!['postgres:', 'postgresql:'].includes(url.protocol) || (url.searchParams.get('schema') || 'public') !== 'public') throw new gate.MigrationGateError('BILLING_DATABASE_TARGET_INVALID');
  if (process.env.PRISMA_SCHEMA_DISABLE_ADVISORY_LOCK) throw new gate.MigrationGateError('MIGRATION_ADVISORY_LOCK_REQUIRED');
  const { PrismaClient } = apiRequire('@prisma/client');
  const client = new PrismaClient({ datasources: { db: { url: dsn } } });
  const prismaRoot = process.env.BILLING_MIGRATION_PRISMA_DIR || path.join(apiRoot, 'prisma');
  try {
    const localTest = ['localhost', '127.0.0.1'].includes(url.hostname)
      && ['billing_ledger_ci', 'billing_ledger_ci_pg18', 'usage_billing_refund_test'].includes(decodeURIComponent(url.pathname.slice(1)));
    let plan, delivery;
    if (mode === 'check' || mode === 'deploy') {
      const planBytes = fs.readFileSync(process.env.BILLING_MIGRATION_PLAN_FILE || '');
      plan = JSON.parse(planBytes);
      if ((!localTest || plan.version === 2) && gate.hash(planBytes) !== process.env.BILLING_MIGRATION_PLAN_SHA256) throw new gate.MigrationGateError('DELIVERY_PLAN_BYTES_CHANGED');
      if (!localTest && plan.version !== 2) throw new gate.MigrationGateError('DELIVERY_PLAN_REQUIRED');
      if (plan.version === 2 && !plan.expectedPostFunctions) throw new gate.MigrationGateError('DELIVERY_POST_PROOF_REQUIRED');
      if (plan.version === 2) {
        const recipeBytes = fs.readFileSync(process.env.BILLING_MIGRATION_RECIPE_FILE || '');
        if (gate.hash(recipeBytes) !== process.env.BILLING_MIGRATION_RECIPE_SHA256) throw new gate.MigrationGateError('DELIVERY_RECIPE_BYTES_CHANGED');
        const recipe = JSON.parse(recipeBytes);
        if (plan.status !== 'reviewed' || plan.recipeSha256 !== deliveryTools.sha(recipe)) throw new gate.MigrationGateError('DELIVERY_REVIEW_REQUIRED');
        delivery = deliveryTools.materialize(recipe, prismaRoot);
      }
    }
    const candidate = gate.readCandidate(prismaRoot);
    const snapshot = await gate.inspectDatabase(client, dsn);
    if (mode === 'inspect') {
      const comparison = gate.compareHistory(candidate, snapshot);
      console.log(JSON.stringify({ artifactSha256: candidate.sha256, target: snapshot.target,
        issues: comparison.issues, pending: comparison.pending, functions: snapshot.functions }, null, 2));
      if (comparison.issues.length) process.exitCode = 1;
      return;
    }
    if (mode === 'draft') {
      const recipe = deliveryTools.candidateRecipe(process.env.BILLING_MIGRATION_PROFILE_ID, snapshot);
      const applied = new Set(recipe.appliedHistory.map(row => row.name));
      const migrationMap = new Map(candidate.migrations.map(row => [row.name, row]));
      for (const entry of recipe.archives) migrationMap.set(entry.name, { name: entry.name, sha256: entry.sha256 });
      const pending = [...migrationMap.values()].filter(row => !applied.has(row.name)).sort((a,b) => a.name.localeCompare(b.name));
      console.log(JSON.stringify({ recipe, plan: { version: 2, operationId: 'BUG-REFUND-01', deliveryBundleSha256:process.env.BILLING_MIGRATION_DELIVERY_BUNDLE_SHA256||null, status: 'candidate', reviewReference: '', windowReference: '',
        migrationRole: snapshot.target.role,
        expectedPostFunctions: null,
        endpointSha256: recipe.target.endpointSha256, database: recipe.target.database, serverVersionNum: recipe.target.serverVersionNum,
        artifactSha256: recipe.artifactSha256, recipeSha256: deliveryTools.sha(recipe), pending, functions: snapshot.functions } }, null, 2));
      return;
    }
    if (mode === 'bootstrap-test') plan = gate.testBootstrapPlan(dsn, candidate, snapshot);
    if (plan.bootstrap === true && mode !== 'bootstrap-test') throw new gate.MigrationGateError('TEST_BOOTSTRAP_MODE_REQUIRED');
    if (mode === 'check') {
      if(plan.version===2) deliveryTools.verifyDelivery(candidate,snapshot,plan,delivery);
      const result = gate.verifyPlan(candidate, snapshot, plan, delivery);
      apiRequire('./scripts/billing-refund-migration-scope.cjs').verifyOwnedPending(result.pending);
      console.log(JSON.stringify({ status: 'VERIFIED', pending: result.pending }));
      return;
    }
    const execute = async () => {
      const before=await gate.inspectDatabase(client,dsn);
      const candidate=gate.readCandidate(prismaRoot);
      gate.verifyPlan(candidate,before,plan,delivery);
      if(plan.version===2) deliveryTools.verifyDelivery(candidate,before,plan,delivery);
      return gate.deployChecked({ client, dsn, prismaRoot, plan, delivery, apply: () => new Promise((resolve, reject) => {
      // 不通过 shell 拼接 DSN，不关闭 Prisma 内置锁。迁移窗口必须排他，旧直连入口须先停用。
      const child = spawn(process.execPath, [apiRequire.resolve('prisma/build/index.js'), 'migrate', 'deploy',
        '--schema', path.join(prismaRoot, 'schema.prisma')], {
        stdio: ['ignore', 'pipe', 'pipe'], env: { ...process.env, DATABASE_URL: dsn },
      });
      // 不转发底层日志，防止 Prisma/连接器错误输出 DSN、SQL 或业务记录。
      child.stdout.resume(); child.stderr.resume();
      const stop = signal => child.kill(signal);
      const terminate = () => stop('SIGTERM');
      const interrupt = () => stop('SIGINT');
      process.once('SIGTERM', terminate); process.once('SIGINT', interrupt);
      child.once('exit', () => {
        process.removeListener('SIGTERM', terminate); process.removeListener('SIGINT', interrupt);
      });
      child.once('error', () => reject(new gate.MigrationGateError('MIGRATION_PROCESS_START_FAILED')));
      child.once('exit', code => code === 0 ? resolve() : reject(new gate.MigrationGateError('MIGRATION_PROCESS_FAILED')));
    }) });
    };
    let result;
    if (plan.version === 2) {
      const coordinatorUrl = new URL(dsn); coordinatorUrl.searchParams.set('connection_limit', '1');
      const coordinator = new PrismaClient({ datasources: { db: { url: coordinatorUrl.href } } });
      try { result = await gate.withMigrationWindow(coordinator, execute); }
      finally { await coordinator.$disconnect(); }
    } else result = await execute();
    console.log(JSON.stringify({ status: 'APPLIED', ...result }));
  } finally { await client.$disconnect(); }
}

if (require.main === module) (['check','deploy'].includes(process.argv[2])
  ? Promise.reject(new gate.MigrationGateError('TRUSTED_REFUND_ENTRY_REQUIRED')) : main()).catch(error => {
  console.error(JSON.stringify({ status: 'REJECTED', code: error instanceof gate.MigrationGateError
    ? error.code : 'MIGRATION_PREFLIGHT_FAILED', details: error instanceof gate.MigrationGateError ? error.details : [] }));
  process.exitCode = 1;
});

module.exports={main};
