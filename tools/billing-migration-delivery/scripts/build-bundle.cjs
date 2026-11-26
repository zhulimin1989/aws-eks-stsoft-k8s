#!/usr/bin/env node
'use strict';
const fs=require('node:fs'),path=require('node:path'),crypto=require('node:crypto');
const root=path.resolve(__dirname,'..');
const hash=bytes=>crypto.createHash('sha256').update(bytes).digest('hex');
/** 外部交付工具/历史材料组成不可变载荷，不把Schema或业务代码复制到GitOps。 */
function build(directory=root){
  const names=['scripts/billing-source.cjs','scripts/billing-migrate-checked.cjs','scripts/billing-migration-delivery.cjs','scripts/billing-applied-history-evidence.cjs'];
  const walk=folder=>{for(const entry of fs.readdirSync(path.join(directory,folder),{withFileTypes:true})){
    const name=folder+'/'+entry.name;if(entry.isSymbolicLink())throw Error('delivery symlink rejected');
    if(entry.isDirectory())walk(name);else if(!name.endsWith('.md'))names.push(name);
  }};
  walk('history');names.sort();
  const files=names.map((name,index)=>{const bytes=fs.readFileSync(path.join(directory,name));return{key:'file'+index,path:name,sha256:hash(bytes),base64:bytes.toString('base64')};});
  const raw=JSON.stringify({version:1,files});
  if(Buffer.byteLength(raw)+files.reduce((n,f)=>n+f.base64.length,0)>1000000)throw Error('delivery ConfigMap exceeds bounded size');
  return raw;
}
module.exports={build};
if(require.main===module)process.stdout.write(build()+'\n');
