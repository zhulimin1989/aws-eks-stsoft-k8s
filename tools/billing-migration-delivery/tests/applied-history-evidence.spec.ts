import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const gate = require(process.env.BILLING_MIGRATION_API_ROOT + '/scripts/billing-migration-preflight.cjs');
const proof = require('../scripts/billing-applied-history-evidence.cjs');
const root = join(__dirname, '../history');
const original = JSON.parse(readFileSync(join(root, 'catalog.json'), 'utf8'))
  .find((row:any) => row.name === '20261030000100_billing_usage_ingress');

describe('target-bound applied-history evidence integrity', () => {
  let directory:string;
  let entry:any;
  let evidence:any;
  const save = () => {
    const bytes = Buffer.from(JSON.stringify(evidence));
    entry.provenance.evidenceSha256 = gate.hash(bytes);
    const file = join(directory, 'evidence', entry.provenance.evidenceSha256 + '.json');
    writeFileSync(file, bytes);
    return file;
  };
  beforeEach(() => {
    directory = mkdtempSync(join(tmpdir(), 'applied-history-evidence-'));
    mkdirSync(join(directory, 'evidence'));
    entry = structuredClone(original);
    evidence = JSON.parse(readFileSync(join(root, 'evidence', original.provenance.evidenceSha256 + '.json'), 'utf8'));
  });
  afterEach(() => rmSync(directory, { recursive:true, force:true }));
  it('rejects changed bytes even when the evidence JSON remains valid', () => {
    const file=save();writeFileSync(file,readFileSync(file,'utf8')+' ');
    expect(()=>proof.readEvidence(entry,directory)).toThrow('EVIDENCE_CHANGED');
  });
  it('rejects missing and symbolic-link evidence', () => {
    const file=save();rmSync(file);
    expect(()=>proof.readEvidence(entry,directory)).toThrow('EVIDENCE_MISSING');
    const elsewhere=join(directory,'outside');writeFileSync(elsewhere,JSON.stringify(evidence));symlinkSync(elsewhere,file);
    expect(()=>proof.readEvidence(entry,directory)).toThrow('EVIDENCE_MISSING');
  });
  it.each(['purpose','source','review','read-only','isolation','future-success','duplicate-target','baseline-hash','duplicate-history','missing-migration'])('rejects invalid evidence despite a recalculated file digest: %s',kind=>{
    if(kind==='purpose')evidence.purpose='pending';
    if(kind==='source')evidence.source.commit='0'.repeat(40);
    if(kind==='review')evidence.reviewReference=' ';
    if(kind==='read-only')evidence.targets[0].readOnly='off';
    if(kind==='isolation')evidence.targets[0].isolation='read committed';
    if(kind==='future-success')evidence.targets[0].finishedAt='2099-01-01T00:00:00Z';
    if(kind==='duplicate-target')evidence.targets.push(structuredClone(evidence.targets[0]));
    if(kind==='baseline-hash')evidence.targets[0].baselineHistorySha256='0'.repeat(64);
    if(kind==='duplicate-history')evidence.targets[0].baselineHistory.push(evidence.targets[0].baselineHistory[0]);
    if(kind==='missing-migration')evidence.targets[0].baselineHistory=evidence.targets[0].baselineHistory.filter((r:any)=>r.name!==entry.name);
    if(['duplicate-history','missing-migration'].includes(kind))evidence.targets[0].baselineHistorySha256=gate.hash(JSON.stringify(evidence.targets[0].baselineHistory));
    save();expect(()=>proof.readEvidence(entry,directory)).toThrow('EVIDENCE_INVALID');
  });
});
