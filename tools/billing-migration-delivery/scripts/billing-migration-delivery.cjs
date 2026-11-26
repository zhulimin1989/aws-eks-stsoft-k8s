'use strict';

const fs = require('node:fs');
const path = require('node:path');
const {gate,apiRoot,apiRequire} = require('./billing-source.cjs');
const historyEvidence = require('./billing-applied-history-evidence.cjs');
const archiveRoot = path.join(__dirname, '..', 'history');
const sha = value => gate.hash(JSON.stringify(value));
const fail = code => { throw new gate.MigrationGateError(code); };
const successHistory = snapshot => snapshot.history.filter(row => row.finished_at && !row.rolled_back_at)
  .map(row => ({ name: row.migration_name, sha256: row.checksum })).sort((a, b) => a.name.localeCompare(b.name));

/** 归档只用于核验既存成功历史，绝不是新的待执行迁移或 checksum 豁免。 */
function catalog() {
  return JSON.parse(fs.readFileSync(path.join(archiveRoot, 'catalog.json'), 'utf8'));
}

function archive(entry, recipe, actualRole) {
  if (!entry || !/^[a-f0-9]{64}$/.test(entry.sha256) || !/^\d{14}_[a-zA-Z0-9_]+$/.test(entry.name)) fail('DELIVERY_ARCHIVE_INVALID');
  const authorized = catalog().find(row => row.name === entry.name && row.sha256 === entry.sha256);
  if (!authorized) fail('DELIVERY_ARCHIVE_SOURCE_UNKNOWN');
  let evidence;
  if (authorized.provenance?.status === 'verified-applied-history') {
    evidence = historyEvidence.readEvidence(authorized, archiveRoot);
    if (recipe) historyEvidence.verifyEvidence({ ...entry, provenance: authorized.provenance }, evidence,
      recipe, gate.readCandidate(path.join(apiRoot, 'prisma')), actualRole);
  } else if (authorized.provenance?.status !== 'verified-functional-lineage'
      || !/^refs\/remotes\/origin\/(feature|feat|fix|codex)\//.test(authorized.provenance.ref || '')
      || !/^[a-f0-9]{40}$/.test(authorized.provenance.tip || '')) fail('DELIVERY_ARCHIVE_PROVENANCE_UNVERIFIED');
  const file = path.join(archiveRoot, entry.sha256 + '.sql');
  if (!fs.lstatSync(file).isFile() || fs.lstatSync(file).isSymbolicLink()) fail('DELIVERY_ARCHIVE_FILE_INVALID');
  const bytes = fs.readFileSync(file);
  if (gate.hash(bytes) !== entry.sha256) fail('DELIVERY_ARCHIVE_BYTES_CHANGED');
  return { bytes, source: authorized.source,
    ...(evidence ? { appliedHistoryEvidenceSha256: authorized.provenance.evidenceSha256 } : {}) };
}

function validateRecipe(recipe) {
  if (recipe?.version !== 1 || !/^[a-z0-9-]+$/.test(recipe.profileId || '')
      || !/^[a-f0-9]{64}$/.test(recipe.baseArtifactSha256 || '')
      || !/^[a-f0-9]{64}$/.test(recipe.artifactSha256 || '')
      || !Array.isArray(recipe.appliedHistory) || !Array.isArray(recipe.archives)
      || !recipe.target || !/^[a-f0-9]{64}$/.test(recipe.target.endpointSha256 || '')
      || !/^\d{6}$/.test(recipe.target.serverVersionNum || '') || !recipe.target.database) fail('DELIVERY_RECIPE_INVALID');
  const names = new Set();
  for (const entry of recipe.archives) {
    if (names.has(entry.name)) fail('DELIVERY_ARCHIVE_DUPLICATE');
    names.add(entry.name);
    const original = archive(entry, recipe);
    if ((entry.appliedHistoryEvidenceSha256 || null) !== (original.appliedHistoryEvidenceSha256 || null)) fail('DELIVERY_HISTORY_EVIDENCE_CHANGED');
    if (JSON.stringify(entry.source) !== JSON.stringify(original.source)) fail('DELIVERY_ARCHIVE_SOURCE_CHANGED');
    if (!recipe.appliedHistory.some(row => row.name === entry.name && row.sha256 === entry.sha256)) fail('DELIVERY_ARCHIVE_NOT_APPLIED');
  }
}

/** 使用镜像中的当前 Schema 和明确归档生成新目录；不读取数据库、不下载文件、不改原迁移。 */
function materialize(recipe, output, baseRoot = path.join(apiRoot, 'prisma')) {
  validateRecipe(recipe);
  const base = gate.readCandidate(baseRoot);
  if (base.sha256 !== recipe.baseArtifactSha256) fail('DELIVERY_BASE_ARTIFACT_CHANGED');
  // 即使 staging 已存在，也必须证明它只能由当前包及已声明/授权归档推导。
  // 不能靠省略 archives 再填写现场目录摘要跳过来源门禁。
  const declared = new Map(base.migrations.map(row => [row.name, row]));
  for (const entry of recipe.archives) declared.set(entry.name, {name: entry.name, sha256: entry.sha256});
  if (sha({schemaSha256: base.schemaSha256, lockSha256: base.lockSha256,
    migrations: [...declared.values()].sort((a,b) => a.name < b.name ? -1 : a.name > b.name ? 1 : 0)}) !== recipe.artifactSha256) fail('DELIVERY_ARTIFACT_MISMATCH');
  if (fs.existsSync(output)) {
    // check 后 deploy 可复用逐字相同的包；绝不覆盖已有目录或把不一致目录清空。
    if (gate.readCandidate(output).sha256 !== recipe.artifactSha256) fail('DELIVERY_OUTPUT_ALREADY_EXISTS');
    return { recipe, sha256: sha(recipe) };
  }
  fs.mkdirSync(output, { recursive: true });
  try {
    fs.copyFileSync(path.join(baseRoot, 'schema.prisma'), path.join(output, 'schema.prisma'));
    fs.mkdirSync(path.join(output, 'migrations'));
    fs.copyFileSync(path.join(baseRoot, 'migrations/migration_lock.toml'), path.join(output, 'migrations/migration_lock.toml'));
    for (const entry of base.migrations) {
      fs.mkdirSync(path.join(output, 'migrations', entry.name));
      fs.copyFileSync(path.join(baseRoot, 'migrations', entry.name, 'migration.sql'), path.join(output, 'migrations', entry.name, 'migration.sql'));
    }
    for (const entry of recipe.archives) {
      const directory = path.join(output, 'migrations', entry.name);
      fs.mkdirSync(directory, { recursive: true });
      fs.writeFileSync(path.join(directory, 'migration.sql'), archive(entry).bytes);
    }
    if (gate.readCandidate(output).sha256 !== recipe.artifactSha256) fail('DELIVERY_ARTIFACT_MISMATCH');
  } catch (error) { fs.rmSync(output, { recursive: true, force: true }); throw error; }
  return { recipe, sha256: sha(recipe) };
}

/** 计划必须显式评审；目标、成功历史、归档来源和完整包摘要都严格相等。 */
function verifyDelivery(candidate, snapshot, plan, delivery) {
  if (!delivery || plan.status !== 'reviewed' || typeof plan.reviewReference !== 'string' || !plan.reviewReference.trim()
      || typeof plan.windowReference !== 'string' || !plan.windowReference.trim()) fail('DELIVERY_REVIEW_REQUIRED');
  const recipe = delivery.recipe;
  validateRecipe(recipe);
  if (plan.recipeSha256 !== sha(recipe) || delivery.sha256 !== sha(recipe)) fail('DELIVERY_RECIPE_CHANGED');
  if (candidate.sha256 !== recipe.artifactSha256) fail('DELIVERY_ARTIFACT_MISMATCH');
  for (const field of ['endpointSha256', 'database', 'serverVersionNum']) {
    if (recipe.target[field] !== snapshot.target[field]) fail('DELIVERY_TARGET_MISMATCH');
  }
  if (!plan.migrationRole || plan.migrationRole !== snapshot.target.role) fail('DELIVERY_MIGRATION_ROLE_MISMATCH');
  // 部分迁移已提交时，必须重新取证/生成候选/评审；不把原计划自动扩大为恢复授权。
  const applied = successHistory(snapshot);
  if (sha(applied) !== sha(recipe.appliedHistory)) fail('DELIVERY_HISTORY_CHANGED');
  for (const entry of recipe.archives) {
    archive(entry, recipe, snapshot.target.role);
    if (!applied.some(row => row.name === entry.name && row.sha256 === entry.sha256)) fail('DELIVERY_ARCHIVE_NOT_APPLIED');
  }
}

/** 仅生成候选：缺少原始 SQL 来源就停止，不把现场观察自动批准为发布计划。 */
function candidateRecipe(profileId, snapshot, baseRoot = path.join(apiRoot, 'prisma')) {
  const base = gate.readCandidate(baseRoot);
  const appliedHistory = successHistory(snapshot);
  if (new Set(appliedHistory.map(row => row.name)).size !== appliedHistory.length
      || snapshot.history.some(row => !row.finished_at && !row.rolled_back_at)) fail('DELIVERY_HISTORY_UNRESOLVED');
  const archives = appliedHistory.filter(row => !base.migrations.some(file => file.name === row.name && file.sha256 === row.sha256))
    .map(entry => {
      const original = archive(entry);
      return { ...entry, source: original.source,
        ...(original.appliedHistoryEvidenceSha256 ? { appliedHistoryEvidenceSha256: original.appliedHistoryEvidenceSha256 } : {}) };
    });
  const migrations = new Map(base.migrations.map(row => [row.name, row]));
  for (const entry of archives) migrations.set(entry.name, { name: entry.name, sha256: entry.sha256 });
  const manifest = { schemaSha256: base.schemaSha256, lockSha256: base.lockSha256,
    migrations: [...migrations.values()].sort((a, b) => a.name < b.name ? -1 : a.name > b.name ? 1 : 0) };
  const recipe = { version: 1, profileId, target: { endpointSha256: snapshot.target.endpointSha256,
    database: snapshot.target.database, serverVersionNum: snapshot.target.serverVersionNum || snapshot.target.version },
    baseArtifactSha256: base.sha256, artifactSha256: sha(manifest), appliedHistory, archives };
  validateRecipe(recipe);
  return recipe;
}

module.exports = { sha, successHistory, validateRecipe, materialize, verifyDelivery, candidateRecipe };
