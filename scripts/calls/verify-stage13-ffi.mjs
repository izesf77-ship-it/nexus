#!/usr/bin/env node
// NEXUS stage-13 QA: verifies the raw MLS roster C ABI contract from the probe
// (`scripts/calls/e2e-stage13.ps1` builds/runs .tools/stage13qa/ffi-probe, which
// calls nexus_members_json / nexus_member_leaves_json exactly like the mobile
// hosts do).
//
// What must hold (the frozen contract the strict Swift parser relies on):
//   * nexus_members_json returns [{leaf_index, identity:[raw bytes],
//     signature_key:[32 raw bytes]}] for a real group — lossless identities;
//   * nexus_member_leaves_json describes the same leaves/identities (parity),
//     with identity as a string (documented lossy, U+FFFD for invalid UTF-8);
//   * a missing group is a hard FFI error ("unknown group"), never [];
//   * a real single-member group reports its creator (not []);
//   * a null handle is a hard error ("null client");
//   * non-UTF-8 identity bytes are preserved byte-for-byte by members_json so
//     the strict Swift parser can reject them (member_leaves is lossy — the
//     reason the strict path must not use it).
//
// Usage: node scripts/calls/verify-stage13-ffi.mjs --probe <ffi-roster-probe.json> [--report-dir DIR] [--json-only]

import fs from 'node:fs';
import path from 'node:path';

function parseArgs(argv) {
  const args = { probe: '', reportDir: '', jsonOnly: false };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--probe') args.probe = argv[++i];
    else if (a === '--report-dir') args.reportDir = argv[++i];
    else if (a === '--json-only') args.jsonOnly = true;
    else if (a === '--help' || a === '-h') {
      console.log('usage: node verify-stage13-ffi.mjs --probe FILE [--report-dir DIR] [--json-only]');
      process.exit(0);
    }
  }
  return args;
}

const args = parseArgs(process.argv.slice(2));
if (!args.probe) {
  console.error('missing --probe <ffi-roster-probe.json>');
  process.exit(2);
}

let probe;
try {
  probe = JSON.parse(fs.readFileSync(args.probe, 'utf8'));
} catch (e) {
  console.error(`cannot read probe report ${args.probe}: ${e.message}`);
  process.exit(2);
}
const cases = probe.cases || {};
const checks = [];

function record(id, title, ok, detail) {
  checks.push({ id, title, status: ok ? 'PASS' : 'FAIL', detail });
}

function shapeArray(membersCase) {
  const shape = membersCase?.members_json?.shape;
  return shape && shape.json_type === 'array' ? shape : null;
}

function sorted(v) { return (v || []).slice().sort(); }

// --- Real two-member group: full byte-array contract + parity --------------
for (const name of ['a', 'b']) {
  const c = cases[`real_group_${name}`];
  if (!c) { record(`ffi.real_group_${name}`, `real two-member group (client ${name})`, false, 'case missing from probe'); continue; }
  const m = c.members_json || {};
  const l = c.leaves_json || {};
  const shape = shapeArray(c);
  const ids = sorted(m.identities);
  const ok = m.rc === 0
    && shape !== null
    && shape.length === 2
    && Array.isArray(shape.element_types) && shape.element_types.every((t) => t === 'object')
    && Array.isArray(shape.identity_encoding) && shape.identity_encoding.every((e) => e.encoding === 'byte-array')
    && c.epoch?.rc === 0 && c.epoch?.value === 1
    && JSON.stringify(ids) === JSON.stringify(['stage13-alice-device', 'stage13-bob-device']);
  record(`ffi.real_group_${name}`, `real two-member group (client ${name})`, ok,
    `members rc=${m.rc} shape=${JSON.stringify(shape)} identities=${JSON.stringify(ids)} epoch=${c.epoch?.value}`);
  const parityOk = c.parity?.equal === true
    && l.rc === 0
    && JSON.stringify(sorted(c.parity?.members_identities)) === JSON.stringify(sorted(c.parity?.leaves_identities));
  record(`ffi.real_group_${name}_parity`, `members/leaves identity parity (client ${name})`, parityOk,
    `members=${JSON.stringify(c.parity?.members_identities)} leaves=${JSON.stringify(c.parity?.leaves_identities)} equal=${c.parity?.equal}`);
}

// --- Single member group: empty is a state, not an error; creator present ---
{
  const c = cases.single_member_group;
  const identityList = (c?.members_json?.identities)
    || (c?.parity?.members)
    || [];
  const ok = !!c
    && c.members_json?.rc === 0
    && shapeArray(c)?.length === 1
    && JSON.stringify(sorted(identityList)) === JSON.stringify(['stage13-alice-device'])
    && c.leaves_json?.rc === 0
    && c.parity?.equal === true;
  record('ffi.single_member', 'single-member group reports its real creator (not [])', ok,
    c ? `members=${JSON.stringify(identityList)} leaves=${JSON.stringify(c.leaves_json?.identities || c.parity?.leaves)} parity=${c.parity?.equal}` : 'case missing');
}

// --- Missing group / null handle are hard errors ---------------------------
{
  const m = cases.no_group_members || {};
  const l = cases.no_group_leaves || {};
  const ok = m.rc !== 0 && /unknown group/i.test(m.error || '')
    && l.rc !== 0 && /unknown group/i.test(l.error || '');
  record('ffi.unknown_group_error', 'missing group is a strict error, never an empty roster', ok,
    `members rc=${m.rc} err=${JSON.stringify(m.error)}; leaves rc=${l.rc} err=${JSON.stringify(l.error)}`);
}
{
  const c = cases.null_client_error || {};
  const ok = c.rc !== 0 && /null client/i.test(c.error || '');
  record('ffi.null_client_error', 'null client handle is a strict error', ok, `rc=${c.rc} err=${JSON.stringify(c.error)}`);
}

// --- Non-UTF-8 identity: lossless on members_json, lossy on leaves ----------
{
  const c = cases.non_utf8_identity;
  const expectedHex = ['66', 'ff', 'fe', '67'];
  const bytesHex = (c?.members_json?.identity_bytes || []).map((b) => b.toString(16).padStart(2, '0'));
  const ok = !!c
    && c.valid_utf8 === false
    && JSON.stringify(bytesHex) === JSON.stringify(expectedHex)
    && c.members_json?.rc === 0
    && (c.leaves_json?.rc !== 0 || /[\uFFFD]/.test(c.leaves_json?.identity_string || ''));
  record('ffi.non_utf8_identity', 'non-UTF-8 identity preserved by members_json (strict parser can reject it)', ok,
    `members identity bytes=[${bytesHex}] leaves identity=${JSON.stringify(c?.leaves_json?.identity_string)}`);
}

// --- After removal: parity and one remaining member ------------------------
{
  const c = cases.after_remove_parity;
  const ok = !!c
    && c.remove_rc === 0
    && c.parity?.equal === true
    && shapeArray({ members_json: c.members_json })?.length === 1;
  record('ffi.after_remove_parity', 'roster shrinks with parity after a remove commit', ok,
    c ? `members_len=${c.members_json?.shape?.length} leaves=${JSON.stringify(c.parity?.leaves_identities)}` : 'case missing');
}

// --- Evidence that the original defect class is what the probe observes ----
{
  const c = cases.real_group_a;
  const ok = !!c && c.members_json?.swift_string_array_cast === null;
  record('ffi.original_bug_shape', 'members_json keeps raw byte identities (old Swift [String] cast cannot read it)', ok,
    `swift_string_array_cast=${JSON.stringify(c?.members_json?.swift_string_array_cast)}`);
}

const counts = {
  total: checks.length,
  passed: checks.filter((x) => x.status === 'PASS').length,
  failed: checks.filter((x) => x.status === 'FAIL').length,
};
const report = {
  kind: 'stage13-ffi-roster',
  generatedAt: new Date().toISOString(),
  probe: path.resolve(args.probe),
  counts,
  checks,
};
const out = JSON.stringify(report, null, 2);
if (args.reportDir) {
  fs.mkdirSync(args.reportDir, { recursive: true });
  fs.writeFileSync(path.join(args.reportDir, 'stage13-ffi-report.json'), out + '\n');
}
if (args.jsonOnly) {
  console.log(out);
} else {
  for (const c of checks) console.log(`[${c.status}] ${c.id} — ${c.title}\n        ${c.detail}`);
  console.log(`\nstage-13 FFI roster probe: ${counts.passed} PASS, ${counts.failed} FAIL (${counts.total} checks)`);
  if (args.reportDir) console.log(`report: ${path.join(args.reportDir, 'stage13-ffi-report.json')}`);
}
process.exit(counts.failed > 0 ? 1 : 0);
