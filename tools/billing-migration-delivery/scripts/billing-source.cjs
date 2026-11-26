'use strict';
const path=require('node:path'),fs=require('node:fs');
const apiRoot=process.env.BILLING_MIGRATION_API_ROOT || process.cwd();
if(!fs.existsSync(path.join(apiRoot,'scripts/billing-migration-preflight.cjs')))throw Error('BILLING_MIGRATION_API_ROOT must identify the Billing API artifact');
const apiRequire=require('node:module').createRequire(path.join(apiRoot,'package.json'));
module.exports={apiRoot,apiRequire,gate:apiRequire('./scripts/billing-migration-preflight.cjs')};
