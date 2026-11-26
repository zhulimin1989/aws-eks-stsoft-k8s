import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const gate = require(process.env.BILLING_MIGRATION_API_ROOT + '/scripts/billing-migration-preflight.cjs');
const refundScope = require(process.env.BILLING_MIGRATION_API_ROOT + '/scripts/billing-refund-migration-scope.cjs');
const delivery = require('../scripts/billing-migration-delivery.cjs');
const base = join(process.env.BILLING_MIGRATION_API_ROOT!, 'prisma');
const saved = JSON.parse(readFileSync(join(__dirname, '../docs/candidates/nprod-beijing.json'), 'utf8'));

describe('immutable applied-history delivery', () => {
  let directory: string;
  let recipe: any;
  let snapshot: any;
  let plan: any;
  let bundle: any;
  let candidate: any;
  beforeEach(() => {
    directory = mkdtempSync(join(tmpdir(), 'billing-delivery-'));
    // 合成历史以保存的已应用记录为基础，补入当前源码新增的非退款迁移。
    // 它只供本地单测使用，不改变目标库历史或已评审候选。
    const controlledHistory = saved.recipe.appliedHistory
      .map((row: any) => ({migration_name: row.name, checksum: row.sha256, finished_at: new Date()}));
    const appliedNames = new Set(controlledHistory.map((row: any) => row.migration_name));
    for (const row of gate.readCandidate(base).migrations) {
      if (!refundScope.OWNED_MIGRATIONS.includes(row.name) && !appliedNames.has(row.name)) {
        controlledHistory.push({migration_name: row.name, checksum: row.sha256, finished_at: new Date()});
      }
    }
    recipe = delivery.candidateRecipe('isolated-unit-history', {target: saved.recipe.target, history: controlledHistory}, base);
    snapshot = {target:{...recipe.target,role:'local-owner',readOnly:'on',historyExists:true},
      history:recipe.appliedHistory.map((row:any)=>({migration_name:row.name,checksum:row.sha256,finished_at:new Date(),rolled_back_at:null})),
      functions:Object.fromEntries(gate.REQUIRED_FUNCTIONS.map((name:string)=>[name,gate.hash(name)]))};
    bundle = delivery.materialize(recipe,join(directory,'prisma'),base);
    candidate = gate.readCandidate(join(directory,'prisma'));
    plan = {...structuredClone(saved.plan),status:'reviewed',migrationRole:'local-owner',reviewReference:'isolated-test-review',windowReference:'isolated-test-window',functions:{...snapshot.functions},recipeSha256:delivery.sha(recipe),artifactSha256:recipe.artifactSha256,
      pending:gate.compareHistory(candidate,snapshot).pending};
  });
  afterEach(()=>rmSync(directory,{recursive:true,force:true}));
  it('does not accept an existing staging directory with undeclared historical substitutions', () => {
    const forged = {...recipe, archives: []};
    expect(() => delivery.materialize(forged, join(directory, 'prisma'), base))
      .toThrow('DELIVERY_ARTIFACT_MISMATCH');
  });
  it('rejects an environment archive without fixed target-bound evidence', () => {
    const unproven=structuredClone(saved.recipe);
    delete unproven.archives.find((row:any)=>row.name==='20261030000100_billing_usage_ingress').appliedHistoryEvidenceSha256;
    expect(() => delivery.materialize(unproven, join(directory, 'blocked'), base))
      .toThrow('DELIVERY_HISTORY_EVIDENCE_CHANGED');
  });
  it('preserves all original bytes and permits only the exact reviewed pending',()=>{
    expect(gate.verifyPlan(candidate,snapshot,plan,bundle).pending).toEqual(plan.pending);
    expect(plan.pending.some((row:any)=>row.name==='20261103000300_voucher_expiry_cash_leg_restore')).toBe(false);
    for(const entry of recipe.archives) expect(gate.hash(readFileSync(join(directory,'prisma/migrations',entry.name,'migration.sql')))).toBe(entry.sha256);
  });
  it.each(['candidate','review','window','role','target','recipe','history','function','pending','artifact'])('rejects unreviewed or changed input: %s',kind=>{
    if(kind==='candidate')plan.status='candidate';
    if(kind==='review')plan.reviewReference='';
    if(kind==='window')plan.windowReference='';
    if(kind==='role')snapshot.target.role='runtime';
    if(kind==='target')snapshot.target.endpointSha256=gate.hash('other');
    if(kind==='recipe')plan.recipeSha256=gate.hash('other');
    if(kind==='history')snapshot.history.pop();
    if(kind==='function')snapshot.functions[gate.REQUIRED_FUNCTIONS[0]]=gate.hash('other');
    if(kind==='pending')plan.pending=[];
    if(kind==='artifact')plan.artifactSha256=gate.hash('other');
    expect(()=>gate.verifyPlan(candidate,snapshot,plan,bundle)).toThrow();
  });
  it('does not turn archived compensation into a pending repair',()=>{
    snapshot.history=snapshot.history.filter((row:any)=>row.migration_name!=='20261103000300_voucher_expiry_cash_leg_restore');
    plan.pending=gate.compareHistory(candidate,snapshot).pending;
    expect(()=>gate.verifyPlan(candidate,snapshot,plan,bundle)).toThrow('HISTORY_CHANGED');
  });
  it('rejects unknown source bytes and changed canonical base',()=>{
    const unknown=structuredClone(recipe);unknown.archives[0].sha256=gate.hash('unknown');
    expect(()=>delivery.materialize(unknown,join(directory,'unknown'),base)).toThrow('SOURCE_UNKNOWN');
    const changed=structuredClone(recipe);changed.baseArtifactSha256=gate.hash('wrong');
    expect(()=>delivery.materialize(changed,join(directory,'changed'),base)).toThrow('BASE_ARTIFACT_CHANGED');
  });
  it('rejects successful partial progress until a new candidate is reviewed',()=>{
    const next=plan.pending.shift();snapshot.history.push({migration_name:next.name,checksum:next.sha256,finished_at:new Date(),rolled_back_at:null});
    expect(()=>gate.verifyPlan(candidate,snapshot,plan,bundle)).toThrow('HISTORY_CHANGED');
  });
  it('keeps rolled-back failures while accepting a fresh reviewed retry',()=>{
    snapshot.history.push({migration_name:plan.pending[0].name,checksum:plan.pending[0].sha256,finished_at:null,rolled_back_at:new Date()});
    expect(()=>gate.verifyPlan(candidate,snapshot,plan,bundle)).not.toThrow();
  });
  it('never calls Prisma when the archive was substituted after materialization',async()=>{
    writeFileSync(join(directory,'prisma/migrations',recipe.archives[0].name,'migration.sql'),'SELECT 1;');
    const apply=jest.fn();
    await expect(gate.deployChecked({client:{ $transaction:jest.fn().mockResolvedValue(snapshot) },dsn:'unused',prismaRoot:join(directory,'prisma'),plan,delivery:bundle,apply})).rejects.toThrow('HISTORY_REJECTED');
    expect(apply).not.toHaveBeenCalled();
  });
  it('cannot approve a new history version by observing it',()=>{
    const observed=structuredClone(snapshot);observed.history[0].checksum=gate.hash('unrecognized-history');
    expect(()=>delivery.candidateRecipe('observed',observed,base)).toThrow('SOURCE_UNKNOWN');
  });
  it('accepts applied ingress evidence without claiming original functional lineage',()=>{
    expect(()=>delivery.validateRecipe(saved.recipe)).not.toThrow();
    expect(saved.plan.status).toBe('candidate');
    expect(saved.plan.pending.some((row:any)=>row.name==='20261030000100_billing_usage_ingress')).toBe(false);
  });
  it.each(['profile','endpoint','database','version','missing-success','changed-success','unknown-extra','evidence'])('rejects mismatched historical evidence: %s',kind=>{
    const changed=structuredClone(saved.recipe);
    if(kind==='profile')changed.profileId='other-target';
    if(kind==='endpoint')changed.target.endpointSha256=gate.hash('other');
    if(kind==='database')changed.target.database='other-database';
    if(kind==='version')changed.target.serverVersionNum='160015';
    if(kind==='missing-success')changed.appliedHistory=changed.appliedHistory.filter((r:any)=>r.name!=='20261030000100_billing_usage_ingress');
    if(kind==='changed-success')changed.appliedHistory[0].sha256=gate.hash('other');
    if(kind==='unknown-extra')changed.appliedHistory.push({name:'20990101000100_unapproved',sha256:gate.hash('other')});
    if(kind==='evidence')changed.archives.find((r:any)=>r.appliedHistoryEvidenceSha256).appliedHistoryEvidenceSha256=gate.hash('other');
    expect(()=>delivery.validateRecipe(changed)).toThrow('DELIVERY_HISTORY_EVIDENCE_');
  });
  it('allows canonical forward progress but rejects a different observed owner',()=>{
    const changed=structuredClone(saved.recipe);changed.appliedHistory.push(saved.plan.pending[0]);
    expect(()=>delivery.validateRecipe(changed)).not.toThrow();
    const catalog=JSON.parse(readFileSync(join(__dirname,'../history/catalog.json'),'utf8'));
    const authorized=catalog.find((row:any)=>row.name==='20261030000100_billing_usage_ingress');
    const proof=require('../scripts/billing-applied-history-evidence.cjs');
    const evidence=proof.readEvidence(authorized,join(__dirname,'../history'));
    const entry=changed.archives.find((row:any)=>row.name===authorized.name);
    expect(()=>proof.verifyEvidence({...entry,provenance:authorized.provenance},evidence,changed,gate.readCandidate(base),'other-role')).toThrow('ROLE_MISMATCH');
  });
  it('requires all eight exact expected post-migration function hashes',()=>{
    plan.expectedPostFunctions={};
    expect(()=>gate.verifyPlan(candidate,snapshot,plan,bundle)).toThrow('POST_PROOF_INVALID');
  });
  it.each([false,true])('checks reviewed post-functions after a successful migration (drift=%s)',async drift=>{
    plan.expectedPostFunctions={...snapshot.functions};
    const apply=jest.fn(async()=>{
      for(const row of plan.pending)snapshot.history.push({migration_name:row.name,checksum:row.sha256,finished_at:new Date(),rolled_back_at:null});
      if(drift)snapshot.functions[gate.REQUIRED_FUNCTIONS[0]]=gate.hash('unreviewed-function');
    });
    const result=gate.deployChecked({client:{$transaction:jest.fn().mockImplementation(async()=>snapshot)},dsn:'unused',prismaRoot:join(directory,'prisma'),plan,delivery:bundle,apply});
    if(drift)await expect(result).rejects.toThrow('POST_FUNCTION_MISMATCH');
    else expect((await result).postFunctions).toEqual(plan.expectedPostFunctions);
    expect(apply).toHaveBeenCalledTimes(1);
  });
});
