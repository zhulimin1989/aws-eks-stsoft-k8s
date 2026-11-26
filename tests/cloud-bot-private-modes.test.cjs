const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { restorePrivateModes } = require('../nprod-aws-beijing/raytone-cloud-bot/files/restore-private-modes.cjs');
function fixture(run) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(),'cloud-bot-modes-'));
  const marker = path.join(dir,'.fresh-sso-workbench.json');
  fs.writeFileSync(marker,JSON.stringify({schemaVersion:1,kind:'fresh_sso_workbench',executionConfigured:false,productSchemaDigest:'a'.repeat(64)}),{mode:0o600});
  for (const name of ['cloud.sqlite','product.sqlite'])fs.writeFileSync(path.join(dir,name),'preserve existing database bytes',{mode:0o600});
  try { run(dir,marker); } finally { fs.rmSync(dir,{recursive:true,force:true}); }
}
test('fsGroup permission cycle restores private files without changing contents; repeat is idempotent',()=>fixture((dir)=>{
  const before=new Map(fs.readdirSync(dir).map(name=>[name,fs.readFileSync(path.join(dir,name))]));
  for(const name of before.keys())fs.chmodSync(path.join(dir,name),0o660);
  assert.equal(restorePrivateModes(dir).length,3);
  assert.deepEqual(restorePrivateModes(dir),[]);
  for(const [name,bytes] of before){assert.deepEqual(fs.readFileSync(path.join(dir,name)),bytes);assert.equal(fs.statSync(path.join(dir,name)).mode&0o777,0o600);}
}));
test('legacy directory without fresh marker is untouched',()=>fixture((dir,marker)=>{fs.unlinkSync(marker);fs.chmodSync(path.join(dir,'cloud.sqlite'),0o660);assert.deepEqual(restorePrivateModes(dir),[]);assert.equal(fs.statSync(path.join(dir,'cloud.sqlite')).mode&0o777,0o660);}));
for(const kind of ['symlink','hardlink','world-readable','invalid-marker'])test('reject '+kind+' before modifying any file',()=>fixture((dir,marker)=>{
 fs.chmodSync(marker,0o660);
 const db=path.join(dir,'product.sqlite');
 if(kind==='symlink'){fs.renameSync(db,db+'.target');fs.symlinkSync(db+'.target',db);}
 if(kind==='hardlink')fs.linkSync(db,db+'.link');
 if(kind==='world-readable')fs.chmodSync(db,0o664);
 if(kind==='invalid-marker')fs.writeFileSync(marker,'{}');
 assert.throws(()=>restorePrivateModes(dir),/invalid/);
 assert.equal(fs.statSync(marker).mode&0o777,0o660);
}));
