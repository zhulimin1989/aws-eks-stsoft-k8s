'use strict';
const {apiRoot,apiRequire}=require('./billing-source.cjs');
const fs=require('node:fs'),os=require('node:os'),path=require('node:path'),{spawnSync}=require('node:child_process');
const temporary=fs.mkdtempSync(path.join(os.tmpdir(),'delivery-unit-'));
try {
 const config={rootDir:path.resolve(__dirname,'..'),testMatch:['<rootDir>/tests/*.spec.ts'],testEnvironment:'node',transform:{'^.+\\.ts$':[apiRequire.resolve('ts-jest'),{tsconfig:{module:'commonjs',moduleResolution:'node',target:'es2022',esModuleInterop:true,types:['jest','node'],typeRoots:[path.join(apiRoot,'node_modules/@types')]}}]}};
 const file=path.join(temporary,'jest.json');fs.writeFileSync(file,JSON.stringify(config));
 const result=spawnSync(process.execPath,[apiRequire.resolve('jest/bin/jest'),'--config',file,'--runInBand'],{env:{...process.env,BILLING_MIGRATION_API_ROOT:apiRoot},stdio:'inherit'});
 // 启动失败/信号终止时status可为空，不能按0处理；只有正常退出才传播测试退出码。
 if(result.error || result.signal || !Number.isInteger(result.status)) {
   console.error('DELIVERY_TEST_PROCESS_ABNORMAL_EXIT');
   process.exitCode=1;
 } else process.exitCode=result.status;
}finally{fs.rmSync(temporary,{recursive:true,force:true});}
