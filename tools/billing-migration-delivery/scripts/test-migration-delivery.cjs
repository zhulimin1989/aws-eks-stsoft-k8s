#!/usr/bin/env node
'use strict';
// 仅创建带本轮 ownership 标签的一次性 PostgreSQL；不读取任何环境凭证。
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const assert = require('node:assert/strict');
const {apiRoot,apiRequire,gate}=require('./billing-source.cjs');
const { PrismaClient } = apiRequire('@prisma/client');
const delivery = require('./billing-migration-delivery.cjs');
const {build:buildBundle}=require('./build-bundle.cjs');
const repo = path.join(apiRoot, '../..');
const deliveryRoot=path.resolve(__dirname,'..');
const logs = fs.mkdtempSync(path.join(os.tmpdir(), 'billing-history-delivery-'));
const archiveName = '20261103000300_voucher_expiry_cash_leg_restore';
const owner = `billing-delivery-${Date.now()}-${process.pid}`;
const database = 'usage_billing_refund_test';
const referenceDatabase = 'billing_delivery_reference_test';
let container;
let redisContainer, redisPort;

function run(command, args, env, label) {
  const result = spawnSync(command, args, { cwd: repo, env: env || process.env, encoding: 'utf8', timeout: 180000, maxBuffer: 12*1024*1024 });
  fs.writeFileSync(path.join(logs,label+'.log'),(result.stdout||'')+(result.stderr||''),{mode:0o600});
  assert.equal(result.status,0,`${label} failed; retained local log`);
  return result.stdout;
}
function prisma(root, env, label) {
  run(process.execPath,[apiRequire.resolve('prisma/build/index.js'),'migrate','deploy','--schema',path.join(root,'schema.prisma')],env,label);
}
async function damagedFixture(db) {
  const account='ba_personal_652a3519-1fa8-40ec-9a3c-0d6417f60b73';
  const paid='4569bddb-61cf-4dd5-bc5b-6fa46d3190ab',voucher='6cb6c5fd-324d-4585-a118-b3009bd51c77';
  const bad='4a53092d-5d98-46de-bf93-f6f5195c01a1', user='local-historical-user',tenant='local-historical-tenant';
  const at=new Date('2026-07-01T00:00:00Z');
  // 仅造数事务还原迁移前的损坏事实。历史 SQL 执行时所有原始触发器均启用。
  await db.$transaction(async tx=>{
    await tx.$executeRawUnsafe("SET LOCAL session_replication_role='replica'");
    await tx.user.create({data:{id:user,email:'synthetic-history@local.invalid'}});
    await tx.billingAccount.create({data:{id:account,type:'personal',name:'synthetic history only',ownerUserId:user,status:'active',currency:'USD',balanceGrantLedgerStatus:'RECONCILED_V2',balanceGrantLedgerVersion:2,balanceGrantLedgerHash:'LOCAL-HISTORICAL-FIXTURE',balanceGrantLedgerReconciledAt:at}});
    await tx.tenant.create({data:{id:tenant,name:'local history',type:'personal',status:'active',ownerUserId:user,billingAccountId:account}});
    await tx.accountWallet.create({data:{billingAccountId:account,balanceUsd:'3.453081',cashUsd:'3.453081',arrearsUsd:0}});
    await tx.balanceGrant.create({data:{id:paid,userId:user,tenantId:tenant,billingAccountId:account,source:'RECHARGE',paidAmountUsd:5,bonusAmountUsd:0,grantedAmountUsd:5,remainingAmountUsd:'3.453081',remainingPaidAmountUsd:'3.453081',remainingBonusAmountUsd:0,discountRate:1,validFrom:at,createdAt:at}});
    await tx.balanceGrant.create({data:{id:voucher,userId:user,tenantId:tenant,billingAccountId:account,source:'VOUCHER',paidAmountUsd:0,bonusAmountUsd:'.999609',grantedAmountUsd:'.999609',remainingAmountUsd:0,remainingPaidAmountUsd:0,remainingBonusAmountUsd:0,discountRate:0,isExpired:true,validFrom:at,expiresAt:new Date('2026-07-02T00:00:00Z'),createdAt:at}});
    const common={userId:user,tenantId:tenant,billingAccountId:account,createdAt:at};
    await tx.balanceTransaction.create({data:{...common,id:'local-paid-funding',type:'RECHARGE',amountUsd:5,walletDeltaUsd:5,balanceAfterUsd:5,operationKey:`balance:admin-recharge:grant:${paid}`,ledgerSequence:-9600}});
    await tx.balanceTransaction.create({data:{...common,id:'local-voucher-funding',type:'ADJUST',amountUsd:'.999609',walletDeltaUsd:0,balanceAfterUsd:5,description:`voucher:${voucher}`,operationKey:`balance:voucher:grant:${voucher}`,ledgerSequence:-99}});
    await tx.balanceTransaction.create({data:{...common,id:'local-paid-consume',type:'CONSUME',amountUsd:'-.547310',walletDeltaUsd:'-.547310',balanceAfterUsd:'4.452690',ledgerSequence:-98}});
    await tx.balanceConsumptionAllocation.create({data:{...common,id:'local-paid-allocation',balanceTransactionId:'local-paid-consume',balanceGrantId:paid,source:'BALANCE_GRANT',amountUsd:'.547310',recognizedRevenueUsd:'.547310',bonusConsumedUsd:0,discountRate:1,ledgerSequence:-96}});
    await tx.balanceTransaction.create({data:{...common,id:bad,type:'ADJUST',amountUsd:'-.999609',walletDeltaUsd:null,balanceAfterUsd:'3.453081',description:`balance grant expired:${voucher}`,operationKey:`balance:grant-expiry:${voucher}`,ledgerSequence:-96,createdAt:new Date('2026-07-02T00:00:00Z')}});
    await tx.balanceGrantExpiry.create({data:{balanceGrantId:voucher,billingAccountId:account,balanceTransactionId:bad,nominalAmountUsd:'.999609',nominalPaidUsd:0,nominalBonusUsd:'.999609',walletDebitUsd:'.999609',walletDebitPaidUsd:0,walletDebitBonusUsd:'.999609',unbackedAmountUsd:0,unbackedPaidUsd:0,unbackedBonusUsd:0,walletBalanceBeforeUsd:'4.452690',walletBalanceAfterUsd:'3.453081',createdAt:new Date('2026-07-02T00:00:00Z')}});
    // 合成历史中追加净现金影响为零的真实分摊形状，跨上海月界并制造同时间 Keyset 平局。
    // 与原损坏行一起造数；003 执行及所有报表查询时触发器保持启用。
    for (let index=0; index<4; index++) {
      const eventAt=new Date(index<2?'2026-07-31T15:59:59.999Z':'2026-07-31T16:00:00.000Z');
      for (const pure of [false,true]) {
        const key=`local-history-${pure?'voucher':'paid'}-${index}`;
        const amount=new (apiRequire('@prisma/client').Prisma.Decimal)(pure?'0.234567891':'0.123456789');
        const sequence=-90+index*6+(pure?3:0);
        await tx.balanceGrant.create({data:{id:key,userId:user,tenantId:tenant,billingAccountId:account,
          source:pure?'VOUCHER':'RECHARGE',paidAmountUsd:pure?0:amount,bonusAmountUsd:pure?amount:0,
          grantedAmountUsd:amount,remainingAmountUsd:0,remainingPaidAmountUsd:0,remainingBonusAmountUsd:0,
          discountRate:pure?0:1,validFrom:eventAt,createdAt:eventAt}});
        await tx.balanceTransaction.create({data:{...common,id:key+'-funding',type:pure?'ADJUST':'RECHARGE',
          amountUsd:amount,walletDeltaUsd:pure?0:amount,
          balanceAfterUsd:pure?'3.453081':amount.plus('3.453081'),
          operationKey:pure?`balance:voucher:grant:${key}`:`balance:admin-recharge:grant:${key}`,
          description:pure?`voucher:${key}`:'synthetic paid funding',ledgerSequence:sequence,createdAt:eventAt}});
        await tx.balanceTransaction.create({data:{...common,id:key+'-consume',type:'CONSUME',
          amountUsd:amount.negated(),walletDeltaUsd:pure?0:amount.negated(),balanceAfterUsd:'3.453081',
          ledgerSequence:sequence+1,createdAt:eventAt}});
        await tx.balanceConsumptionAllocation.create({data:{...common,id:key+'-allocation',
          balanceTransactionId:key+'-consume',balanceGrantId:key,source:'BALANCE_GRANT',amountUsd:amount,
          recognizedRevenueUsd:pure?0:amount,bonusConsumedUsd:pure?amount:0,discountRate:pure?0:1,
          ledgerSequence:sequence+2,createdAt:eventAt}});
      }
    }

  });
  return {account,paid,voucher};
}

async function testCase(profile, hit, image, voucherSha256) {
  container=owner+'-'+profile+'-'+(hit?'hit':'miss');
  run('docker',['run','-d','--name',container,'--label',`local.validation.owner=${owner}`,'-e','POSTGRES_USER=billing','-e','POSTGRES_PASSWORD=local-only-delivery','-e',`POSTGRES_DB=${database}`,'-p','127.0.0.1::5432',image],undefined,container+'-start');
  const port=JSON.parse(spawnSync('docker',['inspect',container],{encoding:'utf8'}).stdout)[0].NetworkSettings.Ports['5432/tcp'][0].HostPort;
  let dsn=`postgresql://billing:local-only-delivery@127.0.0.1:${port}/${database}`;
  let env={...process.env,BILLING_DATABASE_URL:dsn,DATABASE_URL:dsn};
  let db=new PrismaClient({datasources:{db:{url:dsn}}});
  let actual;
  try {
    for(let i=0;i<40;i++) {try {await db.$queryRawUnsafe('SELECT 1');break;} catch(error) {if(i===39)throw error;await new Promise(r=>setTimeout(r,250));}}
    let saved;
    if(voucherSha256){
      // 受控本地历史，不把缺少完整现场证据的库臆造成某个环境的迁移计划。
      const excluded=new Set(JSON.parse(fs.readFileSync(path.join(deliveryRoot,'docs/candidates/nprod-beijing.json'))).plan.pending.map(row=>row.name));
      const entries=gate.readCandidate().migrations.filter(row=>!excluded.has(row.name));
      const history=entries.map(row=>({migration_name:row.name,checksum:row.name==='20261027002100_voucher_bonus_outside_cash'?voucherSha256:row.sha256,finished_at:new Date(),rolled_back_at:null}));
      const recipe=delivery.candidateRecipe(profile,{target:{endpointSha256:gate.connectionIdentity(dsn),database,serverVersionNum:image.includes('18')?'180003':'160015'},history});
      const applied=new Set(entries.map(row=>row.name));saved={recipe,plan:{pending:gate.readCandidate().migrations.filter(row=>!applied.has(row.name))}};
    }else saved=JSON.parse(fs.readFileSync(
      process.env.DELIVERY_CANDIDATE_FILE && profile==='nprod-beijing'
        ? process.env.DELIVERY_CANDIDATE_FILE
        : path.join(deliveryRoot,'docs/candidates',profile+'.json')));
    const full=path.join(logs,container+'-full');delivery.materialize(saved.recipe,full);
    const baseline=path.join(logs,container+'-baseline');fs.cpSync(full,baseline,{recursive:true});
    for(const pending of saved.plan.pending) fs.rmSync(path.join(baseline,'migrations',pending.name),{recursive:true});
    const compensation=path.join(baseline,'migrations',archiveName);
    const hasCompensation=fs.existsSync(compensation);
    if(hasCompensation)fs.rmSync(compensation,{recursive:true});
    // 不可变旧 00126 原来依赖单独交付的 Release-B，不能按后来空库包装改写历史字节。
    const deferred=path.join(logs,container+'-after-contract');fs.mkdirSync(deferred);
    for(const file of gate.readCandidate(baseline).migrations.filter(row=>row.name>='20260807000126_gateway_terminal_proof_incremental'))
      fs.renameSync(path.join(baseline,'migrations',file.name),path.join(deferred,file.name));
    prisma(baseline,env,container+'-release-a');
    run(process.execPath,[path.join(apiRoot,'scripts/prepare-financial-test-contract.cjs')],{...env,BILLING_MIGRATION_PRISMA_DIR:baseline},container+'-strict-before');
    for(const name of fs.readdirSync(deferred))fs.renameSync(path.join(deferred,name),path.join(baseline,'migrations',name));
    prisma(baseline,env,container+'-historical-baseline');
    let fixture;
    if(hit)fixture=await damagedFixture(db);
    if(hasCompensation){fs.mkdirSync(compensation);fs.copyFileSync(path.join(full,'migrations',archiveName,'migration.sql'),path.join(compensation,'migration.sql'));prisma(baseline,env,container+'-historical-compensation');}
    if(fixture){const wallet=await db.accountWallet.findUniqueOrThrow({where:{billingAccountId:fixture.account}});assert.equal(wallet.cashUsd.toString(),'4.45269');assert.equal(await db.balanceTransaction.count({where:{operationKey:`balance:voucher-expiry-cash-restore:${fixture.voucher}`}}),1);}
    // 在拥有的容器内克隆已由 Prisma 正常生成的历史；不手改迁移元数据。
    // reference 先演练得出后证明，再冻结 actual 的计划；不是从 actual 执行结果自动批准。
    await db.$disconnect();
    run('docker', ['exec', container, 'psql', '-U', 'billing', '-d', 'postgres', '-v', 'ON_ERROR_STOP=1',
      '-c', `CREATE DATABASE ${referenceDatabase} TEMPLATE ${database}`], undefined, container + '-clone');
    const proofDsn=dsn.replace('/'+database,'/'+referenceDatabase);
    prisma(full, {...env,DATABASE_URL:proofDsn,BILLING_DATABASE_URL:proofDsn}, container + '-reference-upgrade');
    const proofDb=new PrismaClient({datasources:{db:{url:proofDsn}}});
    const reference=await gate.inspectDatabase(proofDb,proofDsn);
    const allFunctionSql="SELECT format('%I.%I(%s)',n.nspname,p.proname,oidvectortypes(p.proargtypes)) AS signature,pg_get_functiondef(p.oid) AS definition FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND p.prokind='f' ORDER BY 1";
    const referenceDefinitions=await proofDb.$queryRawUnsafe(allFunctionSql);
    fs.writeFileSync(path.join(logs,container+'-reference-functions.json'),JSON.stringify(referenceDefinitions));
    await proofDb.$disconnect();
    const strictDsn = dsn;
    actual = new PrismaClient({datasources:{db:{url:strictDsn}}});
    const strictEnv = {...env, BILLING_DATABASE_URL:strictDsn, DATABASE_URL:strictDsn};
    const snapshot=await gate.inspectDatabase(actual,strictDsn);
    // 完整历史含 ingress。只在本轮拥有的容器完成原 SQL 重建后，为本地运行时副本登记实际成功证据。
    // 生产 catalog/环境目标不改，不添加跳过目标校验的环境变量或测试后门。
    let checkedEntry=path.join(__dirname,'billing-migrate-checked.cjs');
    let localDelivery=delivery;
    {
      const localApi=path.join(logs,container+'-runtime');
      fs.mkdirSync(path.join(localApi,'scripts'),{recursive:true});
      fs.cpSync(path.join(deliveryRoot,'history'),path.join(localApi,'history'),{recursive:true});
      fs.symlinkSync(path.join(apiRoot,'node_modules'),path.join(localApi,'node_modules'),'dir');
      for(const file of ['billing-migrate-checked.cjs','billing-source.cjs','billing-migration-delivery.cjs','billing-applied-history-evidence.cjs'])
        fs.copyFileSync(path.join(__dirname,file),path.join(localApi,'scripts',file));
      const historyRoot=path.join(localApi,'history');
      if(snapshot.history.some(row=>row.migration_name==='20261030000100_billing_usage_ingress')) {
      const catalog=JSON.parse(fs.readFileSync(path.join(historyRoot,'catalog.json')));
      const entry=catalog.find(row=>row.name==='20261030000100_billing_usage_ingress');
      const success=snapshot.history.find(row=>row.migration_name===entry.name && row.finished_at && !row.rolled_back_at);
      const observed={version:1,purpose:'applied-history-only',name:entry.name,sha256:entry.sha256,source:entry.source,
        reviewReference:'LOCAL-OWNED-HISTORY-RECONSTRUCTION',targets:[{
          profileId:'isolated-'+profile,target:{endpointSha256:snapshot.target.endpointSha256,database:snapshot.target.database,serverVersionNum:snapshot.target.serverVersionNum},
          migrationRole:snapshot.target.role,capturedAt:new Date().toISOString(),finishedAt:new Date(success.finished_at).toISOString(),
          readOnly:snapshot.target.readOnly,isolation:'repeatable read',baselineHistory:delivery.successHistory(snapshot),baselineHistorySha256:delivery.sha(delivery.successHistory(snapshot))}]};
      const bytes=Buffer.from(JSON.stringify(observed,null,2)+'\n');const digest=gate.hash(bytes);
      fs.rmSync(path.join(historyRoot,'evidence'),{recursive:true,force:true});fs.mkdirSync(path.join(historyRoot,'evidence'));
      fs.writeFileSync(path.join(historyRoot,'evidence',digest+'.json'),bytes);
      entry.provenance={status:'verified-applied-history',evidenceSha256:digest};
      fs.writeFileSync(path.join(historyRoot,'catalog.json'),JSON.stringify(catalog,null,2)+'\n');
      }
      localDelivery=require(path.join(localApi,'scripts/billing-migration-delivery.cjs'));
      checkedEntry=path.join(localApi,'scripts/billing-migrate-checked.cjs');
    }
    let recipe=localDelivery.candidateRecipe('isolated-'+profile,snapshot);
    const output=path.join(logs,container+'-checked');
    const applied=new Set(recipe.appliedHistory.map(row=>row.name));
    const files=gate.readCandidate(full).migrations;
    let plan={version:2,operationId:'BUG-REFUND-01',status:'reviewed',reviewReference:'LOCAL-ISOLATED-REVIEW',windowReference:'LOCAL-ISOLATED-WINDOW',migrationRole:'billing',...recipe.target,artifactSha256:recipe.artifactSha256,recipeSha256:delivery.sha(recipe),functions:snapshot.functions,pending:files.filter(row=>!applied.has(row.name)),expectedPostFunctions:reference.functions};
    const checkedRoot=path.resolve(path.dirname(checkedEntry),'..');
    const bundleBytes=buildBundle(checkedRoot);fs.writeFileSync(path.join(checkedRoot,'bundle.json'),bundleBytes);
    plan.deliveryBundleSha256=gate.hash(bundleBytes);
    const initialPendingCount=plan.pending.length;
    const planFile=path.join(logs,container+'-plan.json'),recipeFile=path.join(logs,container+'-recipe.json');
    const traceFile=path.join(logs,container+'-prisma-invocations');
    const preload=path.join(logs,container+'-trace.cjs');
    fs.writeFileSync(preload, `const cp=require('node:child_process'),fs=require('node:fs');const original=cp.spawn;cp.spawn=function(cmd,args,...rest){if(args?.includes('migrate')&&args?.includes('deploy'))fs.appendFileSync(process.env.LOCAL_MIGRATION_TRACE,'Prisma migrate deploy\\n');return original.call(this,cmd,args,...rest);};`);
    let rejectedBeforePrisma=0;
    function invoke(label, overridePlan=plan, overrideRecipe=recipe, overrideEnv={}, expectedCode, expectMigrationFailure=false) {
      fs.writeFileSync(planFile,JSON.stringify(overridePlan));fs.writeFileSync(recipeFile,JSON.stringify(overrideRecipe));
      const before=fs.existsSync(traceFile)?fs.readFileSync(traceFile,'utf8'):'';
      const result=spawnSync(process.execPath,[path.join(apiRoot,'scripts/billing-refund-delivery-entry.cjs'),'deploy'],{cwd:repo,
        env:{...strictEnv,BILLING_MIGRATION_DELIVERY_ROOT:checkedRoot,BILLING_MIGRATION_DELIVERY_BUNDLE_SHA256:gate.hash(bundleBytes),BILLING_MIGRATION_PLAN_FILE:planFile,BILLING_MIGRATION_RECIPE_FILE:recipeFile,
          BILLING_MIGRATION_PLAN_SHA256:gate.hash(fs.readFileSync(planFile)),BILLING_MIGRATION_RECIPE_SHA256:gate.hash(fs.readFileSync(recipeFile)),
          BILLING_MIGRATION_PRISMA_DIR:output,LOCAL_MIGRATION_TRACE:traceFile,NODE_OPTIONS:`${process.env.NODE_OPTIONS||''} --require=${preload}`,...overrideEnv},
        encoding:'utf8',timeout:180000,maxBuffer:1024*1024});
      fs.writeFileSync(path.join(logs,container+'-'+label+'.log'),result.stdout+result.stderr);
      if(expectedCode){assert.notEqual(result.status,0,label);assert.ok(result.stderr.includes(expectedCode),label+': '+result.stderr);
        if(expectMigrationFailure)assert.notEqual(fs.readFileSync(traceFile,'utf8'),before);
        else {assert.equal(fs.existsSync(traceFile)?fs.readFileSync(traceFile,'utf8'):'',before,label+': Prisma must not start');rejectedBeforePrisma++;}}
      else {assert.equal(result.status,0,label+': '+result.stderr);assert.notEqual(fs.readFileSync(traceFile,'utf8'),before);}
    }
    invoke('foreign-pending',{...plan,pending:[...plan.pending,{name:'20261104000200_balance_grant_debt_settlement_exempt',sha256:'0'.repeat(64)}]},recipe,{},'REFUND_FOREIGN_MIGRATION_PENDING');
    invoke('foreign-operation',{...plan,operationId:'other-feature'},recipe,{},'REFUND_MIGRATION_OPERATION_MISMATCH');
    invoke('bad-bundle-bytes',plan,recipe,{BILLING_MIGRATION_DELIVERY_BUNDLE_SHA256:'0'.repeat(64)},'DELIVERY_BUNDLE_BYTES_CHANGED');
    invoke('bad-plan-bundle',{...plan,deliveryBundleSha256:'0'.repeat(64)},recipe,{},'DELIVERY_BUNDLE_BYTES_CHANGED');
    invoke('bad-plan-bytes',plan,recipe,{BILLING_MIGRATION_PLAN_SHA256:'0'.repeat(64)},'DELIVERY_PLAN_BYTES_CHANGED');
    invoke('bad-recipe-bytes',plan,recipe,{BILLING_MIGRATION_RECIPE_SHA256:'0'.repeat(64)},'DELIVERY_RECIPE_BYTES_CHANGED');
    invoke('missing-post-proof',{...plan,expectedPostFunctions:null},recipe,{},'DELIVERY_POST_PROOF_REQUIRED');
    invoke('candidate',{...plan,status:'candidate'},recipe,{},'DELIVERY_REVIEW_REQUIRED');
    invoke('wrong-window',{...plan,windowReference:' '},recipe,{},'DELIVERY_REVIEW_REQUIRED');
    invoke('wrong-role',{...plan,migrationRole:'runtime'},recipe,{},'DELIVERY_MIGRATION_ROLE_MISMATCH');
    invoke('wrong-target',{...plan,endpointSha256:'0'.repeat(64)},recipe,{},'MIGRATION_TARGET_MISMATCH');
    invoke('wrong-recipe',{...plan,recipeSha256:'0'.repeat(64)},recipe,{},'DELIVERY_REVIEW_REQUIRED');
    invoke('wrong-pending',{...plan,pending:[]},recipe,{},'MIGRATION_PENDING_MISMATCH');
    invoke('wrong-function',{...plan,functions:{...plan.functions,[gate.REQUIRED_FUNCTIONS[0]]:'0'.repeat(64)}},recipe,{},'MIGRATION_FUNCTION_MISMATCH');
    invoke('wrong-artifact',{...plan,artifactSha256:'0'.repeat(64)},recipe,{},'MIGRATION_ARTIFACT_MISMATCH');
    if(recipe.archives.some(row=>row.appliedHistoryEvidenceSha256)) {
      for(const kind of ['profile','endpoint','database','version','missing-success','changed-success','unknown-extra','evidence','evidence-missing']) {
        const wrong=structuredClone(recipe);
        if(kind==='profile')wrong.profileId='other-profile';
        if(kind==='endpoint')wrong.target.endpointSha256='f'.repeat(64);
        if(kind==='database')wrong.target.database='other-database';
        if(kind==='version')wrong.target.serverVersionNum='160015';
        if(kind==='missing-success')wrong.appliedHistory=wrong.appliedHistory.filter(row=>row.name!=='20261030000100_billing_usage_ingress');
        if(kind==='changed-success')wrong.appliedHistory[0].sha256='f'.repeat(64);
        if(kind==='unknown-extra')wrong.appliedHistory.push({name:'20990101000100_unapproved',sha256:'f'.repeat(64)});
        if(kind==='evidence-missing')delete wrong.archives.find(row=>row.appliedHistoryEvidenceSha256).appliedHistoryEvidenceSha256;
        if(kind==='evidence')wrong.archives.find(row=>row.appliedHistoryEvidenceSha256).appliedHistoryEvidenceSha256='f'.repeat(64);
        invoke('archive-'+kind,{...plan,recipeSha256:delivery.sha(wrong)},wrong,{},'DELIVERY_HISTORY_EVIDENCE_');
      }
      invoke('archive-owner',{...plan,migrationRole:'other-role'},recipe,{},'DELIVERY_MIGRATION_ROLE_MISMATCH');
      await actual.$executeRawUnsafe("CREATE ROLE local_history_reader LOGIN PASSWORD 'local-only-role'");
      await actual.$executeRawUnsafe('GRANT USAGE ON SCHEMA public TO local_history_reader');
      await actual.$executeRawUnsafe('GRANT SELECT ON ALL TABLES IN SCHEMA public TO local_history_reader');
      const readerUrl=new URL(strictDsn);readerUrl.username='local_history_reader';readerUrl.password='local-only-role';
      invoke('archive-observed-owner',{...plan,migrationRole:'local_history_reader'},recipe,{BILLING_DATABASE_URL:readerUrl.href},'DELIVERY_HISTORY_EVIDENCE_ROLE_MISMATCH');
      const evidenceRoot=path.join(path.dirname(checkedEntry),'../history/evidence');
      const evidenceFile=path.join(evidenceRoot,recipe.archives.find(row=>row.appliedHistoryEvidenceSha256).appliedHistoryEvidenceSha256+'.json');
      const frozenEvidence=fs.readFileSync(evidenceFile);
      try { fs.appendFileSync(evidenceFile,' ');invoke('archive-evidence-bytes',plan,recipe,{},'DELIVERY_BUNDLE_FILE_CHANGED'); }
      finally { fs.writeFileSync(evidenceFile,frozenEvidence); }

    }
    assert.deepEqual(await gate.inspectDatabase(actual,strictDsn),snapshot);
    // 仅在拥有的隔离库注入第二项 DDL 失败，证明首项成功提交不等于整组原子性。
    await actual.$executeRawUnsafe(`CREATE FUNCTION local_delivery_fail_second() RETURNS event_trigger LANGUAGE plpgsql AS $$
      DECLARE r RECORD; BEGIN FOR r IN SELECT object_identity FROM pg_event_trigger_ddl_commands() LOOP
        IF r.object_identity='public.balance_refund_reservation_events' THEN
          RAISE EXCEPTION 'local injected migration failure'; END IF;
      END LOOP; END $$`);
    await actual.$executeRawUnsafe("CREATE EVENT TRIGGER local_delivery_fail_second ON ddl_command_end WHEN TAG IN ('CREATE TABLE') EXECUTE FUNCTION local_delivery_fail_second()");
    invoke('second-migration-failure',plan,recipe,{},'MIGRATION_PROCESS_FAILED',true);
    const partial=await gate.inspectDatabase(actual,strictDsn);
    assert.equal(delivery.successHistory(partial).length,delivery.successHistory(snapshot).length+1);
    const [rolledBack]=await actual.$queryRawUnsafe("SELECT to_regclass('public.balance_refund_reservation_events') IS NULL AS absent");
    assert.equal(rolledBack.absent,true,'failed migration DDL must roll back');
    invoke('unresolved-attempt',plan,recipe,{},'MIGRATION_HISTORY_REJECTED');
    await actual.$executeRawUnsafe('DROP EVENT TRIGGER local_delivery_fail_second');
    await actual.$executeRawUnsafe('DROP FUNCTION local_delivery_fail_second()');
    // 官方 Prisma resolve 仅处理本轮一次性库的失败尝试，不手改记录，不对环境运行。
    run(process.execPath,[apiRequire.resolve('prisma/build/index.js'),'migrate','resolve','--rolled-back',
      '20261102000200_refund_reservation_events','--schema',path.join(output,'schema.prisma')],strictEnv,container+'-local-resolve');
    invoke('partial-progress-needs-review',plan,recipe,{},'DELIVERY_HISTORY_CHANGED');
    const retrySnapshot=await gate.inspectDatabase(actual,strictDsn);
    recipe=localDelivery.candidateRecipe('isolated-'+profile,retrySnapshot);
    plan={...plan,reviewReference:'LOCAL-ISOLATED-RECOVERY-REVIEW',recipeSha256:delivery.sha(recipe),
      pending:gate.compareHistory(gate.readCandidate(output),retrySnapshot).pending,functions:retrySnapshot.functions};
    invoke('strict-checked-upgrade');
    const final=await gate.inspectDatabase(actual,strictDsn);
    assert.deepEqual(gate.compareHistory(gate.readCandidate(output),final),{issues:[],pending:[]});
    assert.deepEqual(final.functions,reference.functions);
    if(fixture)assert.equal((await actual.accountWallet.findUniqueOrThrow({where:{billingAccountId:fixture.account}})).cashUsd.toString(),'4.45269');
    const actualDefinitions=await actual.$queryRawUnsafe(allFunctionSql);
    assert.deepEqual(actualDefinitions,referenceDefinitions);
    fs.writeFileSync(path.join(logs,container+'-actual-functions.json'),JSON.stringify(actualDefinitions));
    invoke('old-plan-after-commit',plan,recipe,{},'DELIVERY_HISTORY_CHANGED');
    const reviewedAfter=localDelivery.candidateRecipe('isolated-'+profile,final);
    const postPlan={...plan,...reviewedAfter.target,artifactSha256:reviewedAfter.artifactSha256,recipeSha256:delivery.sha(reviewedAfter),pending:[],functions:final.functions};
    invoke('reviewed-retry',postPlan,reviewedAfter);
    await db.$disconnect();
    const referenceDsn=dsn;
    db=actual; dsn=strictDsn; env=strictEnv;
    const competitor=new PrismaClient({datasources:{db:{url:dsn}}});
    let entered, release;
    const ready=new Promise(resolve=>entered=resolve),done=new Promise(resolve=>release=resolve);
    const holding=gate.withMigrationWindow(db,async()=>{entered();await done;});
    try{
      await ready;await assert.rejects(gate.withMigrationWindow(competitor,async()=>{throw Error('must not start migration');}),/MIGRATION_WINDOW_BUSY/);
    }finally{release();await holding;}
    await assert.rejects(gate.withMigrationWindow(competitor,async()=>{throw Error('local failure');}),/local failure/);
    assert.equal(await gate.withMigrationWindow(competitor,async()=>true),true);await competitor.$disconnect();
    if(fixture && process.env.DELIVERY_FINANCE_ROOT){
      apiRequire('ts-node').register({transpileOnly:true,project:path.join(apiRoot,'tsconfig.json')});
      const {BillingAdminService}=apiRequire('./src/billing/billing.admin.service');
      const {SystemConfigService}=apiRequire('./src/billing/system-config.service');
      const {FinanceUserIdentityResolver}=apiRequire('./src/billing/finance-user-identity.resolver');
      const contacts=await db.user.findMany({where:{id:'local-historical-user'},select:{id:true,email:true,phone:true,nickname:true}});
      const identity=new FinanceUserIdentityResolver(db,{getFinanceUserContactsByIds:async()=>contacts});
      const compensation=await db.balanceTransaction.findUniqueOrThrow({where:{operationKey:`balance:voucher-expiry-cash-restore:${fixture.voucher}`},select:{createdAt:true}});
      const compensationMonth=new Date(compensation.createdAt.getTime()+8*60*60*1000).toISOString().slice(0,7);
      const [eventYear,eventMonth]=compensationMonth.split('-').map(Number);
      // 003 使用实际数据库时间；读取时钟固定在该事实后一个完整月的上海结束边界，不写死执行月份。
      const asOf=new Date(Date.UTC(eventYear,eventMonth+1,1)-8*60*60*1000);
      let clockReads=0;
      // 唯一数据库替身是快照时钟；公开入口、RR/RO、权限/查询/回放/排序保持真实。
      const clockDb=new Proxy(db,{get(target,key){
        if(key==='$transaction')return (callback,options)=>target.$transaction(tx=>callback(new Proxy(tx,{get(transaction,property){
          if(property==='$queryRaw')return (sql,...values)=>{
            const text=Array.isArray(sql)?sql.join(''):sql?.sql;
            if(text?.trim()==="SELECT\n          (transaction_timestamp() AT TIME ZONE 'UTC')::TIMESTAMP(3) AS \"asOf\"") {
              clockReads++;return Promise.resolve([{asOf}]);
            }
            return transaction.$queryRaw(sql,...values);
          };
          const value=transaction[property];return typeof value==='function'?value.bind(transaction):value;
        }})),options);
        const value=target[key];return typeof value==='function'?value.bind(target):value;
      }});
      const service=new BillingAdminService(undefined,clockDb,undefined,undefined,new SystemConfigService(clockDb),undefined,identity);
      const queries=[];
      for(const month of ['2026-07','2026-08',compensationMonth])for(const tab of ['buyGiftAccountChanges','pureGiftAccountChanges']){
        const request={month,tab,pageSize:1,filterField:'workspace',filterValue:'local-historical-tenant'};
        const pages=[];const cursors=new Set();let cursor;
        do {
          const response=await service.getFinanceReportDetail({...request,cursor});
          pages.push({cursor:cursor||null,result:response});cursor=response.pagination.nextCursor||undefined;
          if(cursor){assert.ok(!cursors.has(cursor),'cursor repeated');cursors.add(cursor);}
          assert.ok(pages.length<20,'keyset did not terminate');
        }while(cursor);
        const overview=await service.getCachedFinanceReportOverview(month,undefined,true,tab,'workspace','local-historical-tenant');
        const pure=tab==='pureGiftAccountChanges';
        const prefix=`local-history-${pure?'voucher':'paid'}-`;
        const expectedBatchNos=month==='2026-07'
          ? [prefix+'1',prefix+'0',pure?fixture.voucher:fixture.paid]
          : month==='2026-08' ? [prefix+'3',prefix+'2',...(pure?[]:[fixture.paid])]
          : pure?[]:[fixture.paid];
        const actualBatchNos=pages.flatMap(page=>page.result.rows).map(row=>row.rechargeBatchNo||row.voucherBatchNo);
        assert.deepEqual(actualBatchNos,expectedBatchNos,'known synthetic facts must appear exactly once in expected order');
        if(month===compensationMonth) {
          assert.equal(overview.monthlySummary[0].adjustCents,100,'003 is an adjustment in its actual Shanghai event month, not July');
          assert.equal(overview.metrics.refundCents,0,'historical compensation is not a refund');
        }
        queries.push({...request,pages,overview,expectedBatchNos});
      }
      assert.ok(queries.filter(query=>query.pages.length>1).length>=4,'both tabs must continue in July and August');
      assert.ok(queries.some(query=>query.pages[0].result.rows.length===0),'zero activity scope required');
      assert.ok(clockReads>=queries.reduce((count,query)=>count+query.pages.length+1,0),'production snapshot clock not exercised');
      console.log(JSON.stringify({historicalPublicScopes:queries.length,pages:queries.reduce((count,query)=>count+query.pages.length,0),clockReads}));
      const file=path.join(logs,'historical-compensation-public-queries.json');fs.writeFileSync(file,JSON.stringify({asOf:asOf.toISOString(),contacts,queries}));
      assert.equal(process.env.DELIVERY_FINANCE_ROOT,'/Users/leozhang/codex/iss-repo/codesphere-finance-refund-unused-balance');
      const financeEnv={...process.env,LANG:'zh_CN.UTF-8',LC_ALL:'zh_CN.UTF-8',REFUND_BILLING_ROOT:repo,LEGACY_BILLING_ROOT:repo,JAVA_TOOL_OPTIONS:'-Djava.io.tmpdir='+process.env.DELIVERY_FINANCE_ROOT+'/.tmp-java',MIGRATION_DELIVERY_JDBC_URL:`jdbc:postgresql://127.0.0.1:${port}/${database}`,MIGRATION_DELIVERY_REPORT_FILE:file};
      const combined=process.env.DELIVERY_REFUND_REGRESSION==='1';
      const finance=spawnSync(combined?'bash':'sh',combined?['scripts/test-refund-reservations.sh']:['./mvnw','-B','-ntp','clean','verify'],{cwd:combined?repo:process.env.DELIVERY_FINANCE_ROOT,env:{...financeEnv,REFUND_FULL_LEDGER_MATRIX:'1',FINANCE_EXPECT_REPAIR_REPORTS:'1',REFUND_FINANCE_ROOT:process.env.DELIVERY_FINANCE_ROOT},encoding:'utf8',timeout:600000,maxBuffer:16*1024*1024});fs.writeFileSync(path.join(logs,'finance-history.log'),finance.stdout+finance.stderr);assert.equal(finance.status,0,'Finance historical public queries failed');
    }
    if(!hit){
      const referenceDb=new PrismaClient({datasources:{db:{url:referenceDsn}}});
      const functions=()=>referenceDb.$queryRawUnsafe("SELECT p.oid::text AS id,md5(pg_get_functiondef(p.oid)) AS hash FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND p.prokind='f' ORDER BY p.oid");
      const before=await functions();
      // 历史重建已经是 V2_CONTRACT；Release-B 只能从 CUTOVER_READY 晋级，重复安装必须拒绝并回滚。
      const retry=spawnSync(process.execPath,[path.join(apiRoot,'scripts/prepare-financial-test-contract.cjs')],{env:{...env,BILLING_DATABASE_URL:referenceDsn,DATABASE_URL:referenceDsn,BILLING_MIGRATION_PRISMA_DIR:output},encoding:'utf8',timeout:60000});
      fs.writeFileSync(path.join(logs,container+'-contract-reentry.log'),retry.stdout+retry.stderr);
      assert.notEqual(retry.status,0);assert.deepEqual(await functions(),before);await referenceDb.$disconnect();
      console.log(JSON.stringify({profile,strictReentryRejected:true,preservedFunctions:before.length}));
    }
    if(process.env.DELIVERY_FULL_MATRIX==='1' && !hit && ['nprod-beijing','uat-shanghai'].includes(profile)){
      run(process.execPath,[apiRequire.resolve('jest/bin/jest'),'--config','apps/api/package.json','--runInBand',
        '--testPathPattern=balance-grant-concurrency.integration|balance-ledger-repair-set-based.integration|refund-compensation-e2e.integration|gateway-settlement-terminal-proof.integration|publisher-pending-admission.integration'],
        {...env,BILLING_MIGRATION_PRISMA_DIR:output,TEST_DATABASE_NAME:database,TEST_INTEGRATION:'1',REDIS_HOST:'127.0.0.1',REDIS_PORT:redisPort},container+'-financial-matrix');
    }
    console.log(JSON.stringify({profile,includesIngress:snapshot.history.some(row=>row.migration_name==='20261030000100_billing_usage_ingress'),environmentRehearsal:false,strictEntry:true,prePrismaRejections:rejectedBeforePrisma,hit,image,status:'PASS',applied:initialPendingCount,recoveryPending:plan.pending.length,artifactSha256:recipe.artifactSha256,allFunctions:Object.values(final.functions).every(Boolean)}));
  } finally {await db.$disconnect();if(actual && actual!==db)await actual.$disconnect();cleanupContainer();}
}
function cleanupContainer(){if(container){const label=spawnSync('docker',['inspect','-f','{{index .Config.Labels "local.validation.owner"}}',container],{encoding:'utf8'});if(label.stdout.trim()===owner)spawnSync('docker',['rm','-f','-v',container]);container=undefined;}}
(async()=>{
  if(process.env.DELIVERY_FULL_MATRIX==='1'){
    redisContainer=owner+'-redis';run('docker',['run','-d','--name',redisContainer,'--label',`local.validation.owner=${owner}`,'-p','127.0.0.1::6379','redis:7-alpine'],undefined,'redis-start');
    redisPort=JSON.parse(spawnSync('docker',['inspect',redisContainer],{encoding:'utf8'}).stdout)[0].NetworkSettings.Ports['6379/tcp'][0].HostPort;
  }
  const selected=(process.env.DELIVERY_CASES||'hit,nprod,shanghai,locked,expiry').split(',');
  if(selected.includes('hit'))await testCase('nprod-beijing',true,'postgres:18.3');
  if(selected.includes('nprod'))await testCase('nprod-beijing',false,'postgres:18.3');
  if(selected.includes('shanghai'))await testCase('uat-shanghai',false,process.env.DELIVERY_PG16_IMAGE || 'postgres:16.15');
  if(selected.includes('locked'))await testCase('local-voucher-locked',false,'postgres:18.3','03a7ed3ee07fb0d69cde43e74c06aadec20343680d6e88f95ccc5b5e106e6435');
  if(selected.includes('expiry'))await testCase('local-voucher-expiry',false,'postgres:18.3','6021b8a437a46ed75f6889eeadcb0403e7f741c1194ab6b9ec2e028f4e491fd6');
})().catch(error=>{console.error(error.message);process.exitCode=1;}).finally(()=>{
  cleanupContainer();if(redisContainer && spawnSync('docker',['inspect','-f','{{index .Config.Labels "local.validation.owner"}}',redisContainer],{encoding:'utf8'}).stdout.trim()===owner)spawnSync('docker',['rm','-f','-v',redisContainer]);
  console.log('Local delivery logs: '+logs);
});
