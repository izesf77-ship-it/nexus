#!/usr/bin/env node
// NEXUS stage-15 QA: E2EE call-handshake evidence matrix.
//
// Aggregates the reports produced by the stage-15 run into one row per handshake
// stage, with the evidence for each row and the failure cause classes the run
// distinguishes. Nothing here is a hard-coded "PASS": every row is derived from
// an executed report and is SKIPPED when its evidence is missing. A skipped row
// is never a pass.
//
// Stages: call created/invite/accept, MLS group/epoch, key export, NXEK sent,
// NXEK delivered, MLS decrypt, peer verify, SDK E2EE, peer-confirmed gate, UI
// gate, and the physical two-device row (BLOCKED on this host).
//
// Usage:
//   node scripts/calls/stage15/build-e2ee-matrix.mjs `
//     --report-dir .tools/call-harness/logs/stage15 `
//     --identity  .../stage15-call-identity-report.json `
//     --message   .../stage15-message-delivery-report.json `
//     --restart   .../stage15-message-restart-report.json `
//     --stage12   .../stage12-e2ee-report.json `
//     --stage13   .../stage13-static-report.json `
//     --browser   .../browser/two-client-calls-report.json `
//     --ci        .../stage15-ci.json
//
// Exit codes: 0 all non-blocked rows PASS; 1 any row FAIL; 2 some row SKIPPED
// (missing evidence) but no FAIL. A skipped row never counts as a pass.

import fs from 'node:fs';
import path from 'node:path';

function parseArgs(argv) {
  const args = {
    reportDir: '', outDir: '', identity: '', message: '', restart: '', stage12: '', stage13: '',
    browser: '', ci: '', label: '',
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--report-dir') args.reportDir = argv[++i];
    else if (a === '--out-dir') args.outDir = argv[++i];
    else if (a === '--identity') args.identity = argv[++i];
    else if (a === '--message') args.message = argv[++i];
    else if (a === '--restart') args.restart = argv[++i];
    else if (a === '--stage12') args.stage12 = argv[++i];
    else if (a === '--stage13') args.stage13 = argv[++i];
    else if (a === '--browser') args.browser = argv[++i];
    else if (a === '--ci') args.ci = argv[++i];
    else if (a === '--label') args.label = argv[++i];
    else if (a === '--help' || a === '-h') {
      console.log('usage: node build-e2ee-matrix.mjs --report-dir DIR [--identity FILE] [--message FILE] [--restart FILE] [--stage12 FILE] [--stage13 FILE] [--browser FILE] [--ci FILE] [--out-dir DIR] [--label TEXT]');
      process.exit(0);
    } else {
      console.error(`unknown argument: ${a}`);
      process.exit(2);
    }
  }
  if (!args.reportDir) {
    console.error('--report-dir is required');
    process.exit(2);
  }
  if (!args.outDir) args.outDir = args.reportDir;
  return args;
}

function readJson(file) {
  if (!file) return null;
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return null;
  }
}

const args = parseArgs(process.argv.slice(2));
const reports = {
  identity: readJson(args.identity),
  message: readJson(args.message),
  restart: readJson(args.restart),
  stage12: readJson(args.stage12),
  stage13: readJson(args.stage13),
  browser: readJson(args.browser),
  ci: readJson(args.ci),
};

function findPhase(report, id) {
  if (!report || !Array.isArray(report.phases)) return null;
  return report.phases.find((p) => p.id === id) || null;
}

function phasePass(report, phaseId) {
  const phase = findPhase(report, phaseId);
  if (!phase) return false;
  if (phase.status === 'SKIPPED' || phase.status === 'BLOCKED') return false;
  return !(phase.steps || []).some((s) => s.status === 'FAILED');
}

function stepExecuted(report, phaseId, needle) {
  const phase = findPhase(report, phaseId);
  if (!phase) return false;
  return (phase.steps || []).some(
    (s) => String(s.name).includes(needle) && s.status !== 'FAILED' && s.status !== 'SKIPPED',
  );
}

function allSteps(report, phaseId) {
  const phase = findPhase(report, phaseId);
  return phase && Array.isArray(phase.steps) ? phase.steps : [];
}

function checkStatus(report, id) {
  if (!report || !Array.isArray(report.checks)) return null;
  const c = report.checks.find((x) => x.id === id);
  return c ? c.status : null;
}

function countFailures(report) {
  if (!report) return { executed: false, failedSteps: 0, failedPhases: 0 };
  const phases = Array.isArray(report.phases) ? report.phases : [];
  return {
    executed: phases.length > 0,
    failedSteps: phases.reduce((n, p) => n + (p.steps || []).filter((s) => s.status === 'FAILED').length, 0),
    failedPhases: phases.filter((p) => p.status === 'FAILED').length,
  };
}

function makeRow({ id, stage, title, evidenceType, require = [], status, why, causes, evidence }) {
  return { id, stage, title, evidenceType, status, why: why || '', causes, evidence: evidence || {}, require };
}

// Evaluate a runtime row against one or more reports. `needs` is a list of
// {report, phase, step} references; all of them must exist and be executed for
// the row to be PASS. The row is SKIPPED when its source report is absent.
function runtimeRow({ id, title, needs, sourceReports, causes, extraEvidence = {}, statusOverride = null }) {
  const missingReports = sourceReports.filter((r) => !reports[r]);
  const evidence = { ...extraEvidence };
  if (missingReports.length) {
    return makeRow({
      id,
      stage: title,
      title,
      evidenceType: 'RUNTIME',
      status: 'SKIPPED',
      why: `missing report(s): ${missingReports.join(', ')}`,
      causes,
      evidence,
    });
  }
  const checks = needs.map((n) => ({
    report: n.report,
    phase: n.phase,
    step: n.step || null,
    ok: n.step ? stepExecuted(reports[n.report], n.phase, n.step) : phasePass(reports[n.report], n.phase),
  }));
  for (const c of checks) evidence[`${c.report}.${c.phase}${c.step ? `.${c.step}` : ''}`] = c.ok;
  const status = statusOverride || (checks.every((c) => c.ok) ? 'PASS' : 'FAIL');
  return makeRow({
    id,
    stage: title,
    title,
    evidenceType: 'RUNTIME',
    status,
    why: checks.filter((c) => !c.ok).map((c) => `missing/failed: ${c.report}.${c.phase}${c.step ? ` -> "${c.step}"` : ''}`).join('; '),
    causes,
    evidence,
  });
}

function staticRow({ id, title, checks, causes, extra = {} }) {
  if (!reports.stage12) {
    return makeRow({
      id, stage: title, title, evidenceType: 'STATIC', status: 'SKIPPED',
      why: 'stage-12 static report missing', causes, evidence: extra,
    });
  }
  const result = {};
  let ok = true;
  for (const checkId of checks) {
    const st = checkStatus(reports.stage12, checkId);
    result[checkId] = st;
    if (st !== 'PASS') ok = false;
  }
  return makeRow({
    id, stage: title, title, evidenceType: 'STATIC', status: ok ? 'PASS' : 'FAIL',
    why: ok ? '' : 'stage-12 static check(s) not PASS',
    causes, evidence: { ...extra, checks: result },
  });
}

const rows = [];

// 1. Call created / invite / accept — the two-account/two-device identity pass.
rows.push(runtimeRow({
  id: 'call.created_invite_accept',
  title: 'Call created / invite / accept with viewer-relative peer on every device',
  needs: [
    { report: 'identity', phase: 'invite' },
    { report: 'identity', phase: 'accept' },
    { report: 'identity', phase: 'end' },
    { report: 'identity', phase: 'reject' },
    { report: 'identity', phase: 'cancel' },
    { report: 'identity', phase: 'db' },
  ],
  sourceReports: ['identity'],
  causes: ['wrong_recipient_peer', 'self_as_callee', 'missing_actor_state', 'stale_outbox_payload'],
  extraEvidence: {
    'identity.counts': reports.identity && reports.identity.counts,
    'identity.api': reports.identity && reports.identity.api,
  },
}));

// 2. MLS group / epoch with two independent clients.
rows.push(runtimeRow({
  id: 'mls.group_epoch',
  title: 'Two independent MLS clients agree on group roster and epoch',
  needs: [
    { report: 'message', phase: 'offline-recovery', step: 'B1 joined the real MLS group from the Welcome' },
    { report: 'message', phase: 'existing-group', step: 'both sides still agree on epoch 1' },
    { report: 'browser', phase: 'e2ee', step: 'MLS call key derived by the real crypto core' },
  ],
  sourceReports: ['message', 'browser'],
  causes: ['welcome_missing', 'epoch_mismatch', 'roster_fork', 'group_create_failure'],
}));

// 3. Key export equality on both call sides.
rows.push(runtimeRow({
  id: 'mls.key_export',
  title: 'Both call sides export the same 32-byte MLS call key',
  needs: [
    { report: 'message', phase: 'nxek-handshake', step: 'both call sides derived the SAME 32-byte media key' },
    { report: 'browser', phase: 'e2ee', step: 'both MLS clients derive the same 32-byte call key' },
  ],
  sourceReports: ['message', 'browser'],
  causes: ['key_export_error', 'roster_digest_mismatch', 'call_id_not_bound'],
}));

// 4. NXEK sent as an opaque MLS application.
rows.push(runtimeRow({
  id: 'nxek.sent',
  title: 'NXEK call-key envelope sent as an opaque MLS application',
  needs: [
    { report: 'message', phase: 'setup', step: 'NXEK envelope sent as an opaque mls_application' },
    { report: 'message', phase: 'nxek-handshake', step: 'the decrypted NXEK plaintext is byte-equal to the sender envelope' },
  ],
  sourceReports: ['message'],
  causes: ['group_missing', 'encrypt_failure', 'send_failure', 'envelope_not_raw'],
  extraEvidence: { static: { 'nxek.send_api': checkStatus(reports.stage12, 'nxek.send_api'), 'nxek.send_once': checkStatus(reports.stage12, 'nxek.send_once') } },
}));

// 5. NXEK delivered through the server and decrypted by the peer.
rows.push(runtimeRow({
  id: 'nxek.delivered',
  title: 'NXEK delivered by the server as ciphertext and decrypted by the peer',
  needs: [
    { report: 'message', phase: 'offline-recovery', step: 'REST recovery: NXEK plaintext equals the real envelope bytes' },
    { report: 'message', phase: 'nxek-handshake', step: 'peer MLS client accepted the envelope' },
  ],
  sourceReports: ['message'],
  causes: ['not_delivered', 'ack_lost', 'outbox_gap', 'decrypt_failure', 'plaintext_leak'],
}));

// 6. MLS decrypt of application messages at the protocol level and on the
// media plane (browser LiveKit frame cryptor, real media).
rows.push(runtimeRow({
  id: 'mls.decrypt',
  title: 'Recipient decrypts the original text; E2EE media decrypts with the MLS key',
  needs: [
    { report: 'message', phase: 'offline-recovery', step: 'REST recovery: text1 decrypts to the ORIGINAL text' },
    { report: 'message', phase: 'offline-recovery', step: 'REST recovery: text2 decrypts to the ORIGINAL text' },
    { report: 'message', phase: 'existing-group', step: 'B1 decrypted live text5 to the ORIGINAL text' },
    { report: 'message', phase: 'existing-group', step: 'A1 decrypted the live reply to the ORIGINAL text' },
    { report: 'browser', phase: 'e2ee', step: 'E2EE: A decrypts B audio' },
    { report: 'browser', phase: 'e2ee', step: 'E2EE: B decrypts A audio' },
    { report: 'browser', phase: 'e2ee', step: 'E2EE: A decrypts B video' },
  ],
  sourceReports: ['message', 'browser'],
  causes: ['wrong_key', 'stale_epoch', 'replay_rejected', 'history_desc_order', 'frame_cryptor_failure'],
}));

// 7. Peer verification of the envelope; negatives.
rows.push(runtimeRow({
  id: 'peer.verify',
  title: 'Peer verifies the envelope; wrong call/group/epoch/roster are rejected',
  needs: [
    { report: 'message', phase: 'nxek-handshake', step: 'peer MLS client accepted the envelope (peer verification passed)' },
    { report: 'message', phase: 'nxek-handshake', step: 'peer rejects an envelope bound to a different call id' },
    { report: 'message', phase: 'nxek-handshake', step: 'a different call id derives a DIFFERENT media key' },
    { report: 'browser', phase: 'wrong-key', step: 'wrong-key: A does not decode B audio' },
  ],
  sourceReports: ['message', 'browser'],
  causes: ['wrong_call', 'wrong_group', 'stale_epoch', 'removed_device', 'confirmation_mismatch'],
  extraEvidence: {
    static: {
      'envelope.binding': checkStatus(reports.stage12, 'envelope.binding'),
      'envelope.epochs': checkStatus(reports.stage12, 'envelope.epochs'),
      'envelope.early_queue': checkStatus(reports.stage12, 'envelope.early_queue'),
    },
  },
}));

// 8. SDK E2EE (real LiveKit insertable-streams frame cryptor in a real browser).
rows.push(runtimeRow({
  id: 'sdk.e2ee',
  title: 'Media SDK reports E2EE active on both sides (real LiveKit, real media)',
  needs: [
    { report: 'browser', phase: 'e2ee', step: 'both clients report E2EE enabled' },
    { report: 'browser', phase: 'e2ee', step: 'no encryption error is reported with equal keys' },
    { report: 'browser', phase: 'e2ee', step: 'the E2EE key never appears in any HTTP request body/URL' },
  ],
  sourceReports: ['browser'],
  causes: ['sdk_not_active', 'key_mismatch', 'frame_cryptor_error', 'key_leak'],
}));

// 9. Peer-confirmed gate (requires SDK-confirmed E2EE AND verified peer epoch).
rows.push(staticRow({
  id: 'gate.peer_confirmed',
  title: 'Active/E2EE gate requires SDK-confirmed E2EE AND the verified peer epoch (fail-closed)',
  checks: ['gate.peer_mandatory', 'gate.timeouts', 'gate.sdk_failure', 'rotation.hooks', 'rotation.rekey_media', 'retire.terminal', 'reconnect.no_stale'],
  causes: ['sdk_unconfirmed', 'peer_epoch_mismatch', 'handshake_timeout', 'early_queue_expired', 'rotation_failure'],
  extra: {
    'tests.swift_cases': checkStatus(reports.stage12, 'tests.swift_cases'),
    'tests.local_execution': checkStatus(reports.stage12, 'tests.local_execution'),
    ci: reports.ci ? { status: reports.ci.status, sha: reports.ci.sha, counts: reports.ci.counts } : null,
  },
}));

// 10. UI claims E2EE only from the gated state.
rows.push(staticRow({
  id: 'ui.gate_only',
  title: 'Call UI claims E2EE only from the service-gated state (iOS + Android)',
  checks: ['ui.gate_only'],
  causes: ['ui_claims_e2ee_before_gate', 'stale_gate_after_rotation'],
}));

// 11. Two physical devices: never executable on this host.
rows.push(makeRow({
  id: 'device.two_sides',
  stage: 'Two physical handsets (iPhone + Android), two call sides',
  title: 'Two physical handsets (iPhone + Android), two call sides',
  evidenceType: 'DEVICE',
  status: 'BLOCKED',
  why: 'no physical devices, no Xcode/Android SDK, no Apple/Google credentials on this host; browser + protocol evidence is not device proof',
  causes: ['device_audio_route', 'callkit_lock_screen', 'cross_device_network', 'camera_mic_permission'],
  evidence: { procedure: 'docs/calls/TESTING.md § Stage 15 / two-device matrix' },
}));

// ---------------------------------------------------------------------------
// Verdict + report
// ---------------------------------------------------------------------------
const counts = {
  rows: rows.length,
  pass: rows.filter((r) => r.status === 'PASS').length,
  fail: rows.filter((r) => r.status === 'FAIL').length,
  skipped: rows.filter((r) => r.status === 'SKIPPED').length,
  blocked: rows.filter((r) => r.status === 'BLOCKED').length,
};
const verdict = counts.fail > 0 ? 'EXECUTED_FAIL' : counts.skipped > 0 ? 'EXECUTED_PASS_WITH_SKIPS' : 'PASS';
const report = {
  kind: 'stage15-e2ee-handshake-matrix',
  generatedAt: new Date().toISOString(),
  label: args.label,
  verdict,
  counts,
  note: 'Runtime rows are derived from executed reports; STATIC rows from the executable source verifier; DEVICE rows are BLOCKED and never counted as pass. SKIPPED = evidence report missing, never a pass.',
  sources: {
    identity: args.identity, message: args.message, restart: args.restart,
    stage12: args.stage12, stage13: args.stage13, browser: args.browser, ci: args.ci,
  },
  rows,
};

fs.mkdirSync(args.outDir, { recursive: true });
const jsonPath = path.join(args.outDir, 'stage15-e2ee-matrix.json');
const mdPath = path.join(args.outDir, 'stage15-e2ee-matrix.md');
fs.writeFileSync(jsonPath, JSON.stringify(report, null, 2));

const md = [];
md.push('# NEXUS stage-15 E2EE call-handshake matrix');
md.push('');
md.push(`Generated: ${report.generatedAt}${args.label ? ` (${args.label})` : ''}`);
md.push('');
md.push(`Verdict: **${verdict}** — ${counts.pass} PASS, ${counts.fail} FAIL, ${counts.skipped} SKIPPED, ${counts.blocked} BLOCKED.`);
md.push('');
md.push('| # | Stage | Evidence | Status | Cause classes distinguished |');
md.push('|---|---|---|---|---|');
rows.forEach((r, i) => {
  const ev = r.evidenceType;
  md.push(`| ${i + 1} | ${r.title} | ${ev} | ${r.status}${r.status !== 'PASS' && r.why ? ` (${r.why})` : ''} | ${r.causes.join(', ')} |`);
});
md.push('');
md.push('Legend: RUNTIME = executed on this host against the real API/PostgreSQL/MLS/LiveKit; STATIC = executable source verifier on the product tree;');
md.push('DEVICE = requires physical handsets (BLOCKED). A SKIPPED row is never a pass.');
md.push('');
fs.writeFileSync(mdPath, md.join('\n'));

console.log(`E2EE matrix: ${verdict} (${counts.pass} pass, ${counts.fail} fail, ${counts.skipped} skipped, ${counts.blocked} blocked)`);
for (const r of rows) console.log(`  ${r.status.padEnd(9)} ${r.id}${r.status !== 'PASS' ? ` — ${r.why}` : ''}`);
console.log(`report: ${jsonPath}`);
console.log(`matrix: ${mdPath}`);

if (counts.fail > 0) process.exit(1);
if (counts.skipped > 0) process.exit(2);
process.exit(0);
