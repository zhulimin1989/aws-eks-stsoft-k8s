#!/usr/bin/env node
'use strict';
// 仅本地 Helm 渲染；不连接集群，不输出包含既有 Secret 的完整渲染结果。
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const { spawnSync } = require('node:child_process');
const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'billing-helm-delivery-'));
// This promotion enables delivery only for Beijing Test. Other regions retain their current jobs.
const charts = ['nprod-aws-beijing'];
let cases = 0;
function render(chart, checked, expected, options = {}) {
  const values = path.join(directory, 'values.json');
  fs.writeFileSync(values, JSON.stringify({migrate:{enabled:true,checked},...options}), {mode:0o600});
  const result = spawnSync('helm',['template','local',`${chart}/codesphere-ops-billing-api`,'-f',values,'--show-only','templates/job.yaml'],{encoding:'utf8'});
  assert.equal(result.status === 0, expected, `${chart}: unexpected Helm result`);
  cases++;
  return result.stdout;
}
try {
  for (const chart of charts) {
    const deliveryBundleJson=require('../tools/billing-migration-delivery/scripts/build-bundle.cjs').build();
    const plan = {operationId:'BUG-REFUND-01',deliveryBundleSha256:crypto.createHash('sha256').update(deliveryBundleJson).digest('hex'),expectedPostFunctions:Object.fromEntries(Array.from({length:8},(_,i)=>['local-function-'+i,'0'.repeat(64)])),version:2,status:'reviewed',reviewReference:'LOCAL-TEST-REVIEW',windowReference:'LOCAL-TEST-WINDOW'};
    const recipeJson = JSON.stringify({version:1,profileId:'local-test'});
    const checked = {planJson:JSON.stringify(plan),recipeJson,deliveryBundleJson};
    const job = render(chart,checked,true);
    assert.match(job,/command: \["node", "scripts\/billing-refund-delivery-entry.cjs", "deploy"\]/);
    const input=spawnSync('helm',['template','local',`${chart}/codesphere-ops-billing-api`,'-f',path.join(directory,'values.json'),'--show-only','templates/migration-input.yaml'],{encoding:'utf8'});
    assert.equal(input.status,0);
    assert.equal((input.stdout.match(/argocd\.argoproj\.io\/sync-options: ServerSideApply=true/g) || []).length, 2,
      'large immutable migration ConfigMaps must avoid client-side last-applied annotations');
    assert.equal(input.stdout.match(/^  namespace: (.+)$/m)[1],job.match(/^  namespace: (.+)$/m)[1]);
    const planBytes=JSON.parse(input.stdout.match(/^  plan.json: (.+)$/m)[1]);
    assert.equal(planBytes,checked.planJson);
    assert.ok(job.includes(crypto.createHash('sha256').update(planBytes).digest('hex')));
    assert.match(job,/BILLING_MIGRATION_PLAN_SHA256/);
    assert.match(job,/BILLING_MIGRATION_RECIPE_SHA256/);
    assert.match(job,/BILLING_MIGRATION_DELIVERY_BUNDLE_SHA256/);
    assert.match(job,/mountPath: \/migration-delivery\s+readOnly: true/);
    const bundleBytes=JSON.parse(input.stdout.match(/^  bundle.json: (.+)$/m)[1]);
    assert.equal(bundleBytes,deliveryBundleJson);
    assert.match(job,/mountPath: \/migration-input\s+readOnly: true/);
    assert.match(job,/value: \/migration-work\/prisma/);
    assert.match(job,/backoffLimit: 0/);
    assert.doesNotMatch(job,/npx prisma migrate deploy/);
    if(chart.startsWith('prod-')) assert.match(job,/name: BILLING_DATABASE_URL[\s\S]*key: BILLING_MIGRATION_DATABASE_URL/);
    const digestJob=render(chart,checked,true,{image:{digest:'sha256:'+'1'.repeat(64)}});
    const deployment=spawnSync('helm',['template','local',`${chart}/codesphere-ops-billing-api`,'-f',path.join(directory,'values.json'),'--show-only','templates/deploy.yaml'],{encoding:'utf8'});
    assert.equal(deployment.status,0);
    const image=text=>text.match(/^\s+image: (.+)$/m)[1].replace(/^"|"$/g,'');
    assert.equal(image(digestJob),image(deployment.stdout),'migration and deployment image must match');
    render(chart,{...checked,planJson:JSON.stringify({...plan,operationId:'other-feature'})},false);
    render(chart,{planJson:'',recipeJson:'',deliveryBundleJson:''},false);
    render(chart,{...checked,deliveryBundleJson:''},false);
    render(chart,{...checked,planJson:JSON.stringify({...plan,deliveryBundleSha256:'0'.repeat(64)})},false);
    render(chart,{...checked,planJson:JSON.stringify({...plan,expectedPostFunctions:null})},false);
    render(chart,{...checked,recipeJson:''},false);
    render(chart,{...checked,planJson:JSON.stringify({...plan,status:'candidate'})},false);
    render(chart,{...checked,planJson:JSON.stringify({...plan,windowReference:' '})},false);
    render(chart,{...checked,planJson:'invalid json'},false);
    render(chart,checked,false,{enterpriseSubjectMigrationRecovery:{enabled:true}});
    const disabledValues = path.join(directory, 'disabled.json');
    fs.writeFileSync(disabledValues, JSON.stringify({migrate:{enabled:false}}), {mode:0o600});
    const defaultRender = spawnSync('helm',['template','local',`${chart}/codesphere-ops-billing-api`,'-f',disabledValues],{encoding:'utf8'});
    assert.equal(defaultRender.status,0);
    assert.doesNotMatch(defaultRender.stdout,/name: codesphere-ops-billing-api-migrate\n/);
    cases++;
  }
  console.log(JSON.stringify({status:'PASS',charts:charts.length,renderCases:cases,environmentWrites:0}));
} finally { fs.rmSync(directory,{recursive:true,force:true}); }
