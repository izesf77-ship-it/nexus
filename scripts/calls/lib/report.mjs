// Structured result reporting for the call harness.
//
// Every phase ends EXECUTED (ran and passed), SKIPPED (with an explicit reason /
// blocker) or FAILED. That distinction is the point: an unavailable browser or
// media server must never be reported as a pass.
import fs from 'node:fs';
import path from 'node:path';

export const STATUS = {
  EXECUTED: 'EXECUTED',
  SKIPPED: 'SKIPPED',
  FAILED: 'FAILED',
};

export class SkipPhase extends Error {
  constructor(reason) {
    super(reason);
    this.isSkip = true;
  }
}

// JSON.stringify throws on BigInt and report details are assembled from many
// layers (HTTP, Playwright, WebRTC stats), so serialize big integers as strings.
// `secrets` are replaced by <redacted> and JWT-shaped strings by <JWT>: the
// harness report must never become a place where keys or tokens are persisted.
export function safeJsonStringify(value, space = 2, secrets = []) {
  const jwtRe = /eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/g;
  return JSON.stringify(
    value,
    (_key, v) => {
      if (typeof v === 'bigint') return v.toString();
      if (typeof v === 'string') {
        let out = v.replace(jwtRe, '<JWT>');
        for (const secret of secrets) {
          if (secret && out.includes(secret)) out = out.split(secret).join('<redacted>');
        }
        return out;
      }
      return v;
    },
    space,
  );
}

export class HarnessReport {
  constructor({ logDir, name = 'two-client-calls' }) {
    this.name = name;
    this.logDir = logDir;
    this.startedAt = new Date().toISOString();
    this.phases = [];
    this.blockers = [];
    this.redactSecrets = [];
    fs.mkdirSync(logDir, { recursive: true });
    this.logPath = path.join(logDir, `${name}.log`);
    this.jsonPath = path.join(logDir, `${name}-report.json`);
    this.summaryPath = path.join(logDir, `${name}-summary.txt`);
    fs.writeFileSync(this.logPath, '');
  }

  addRedactionSecret(secret) {
    if (secret && !this.redactSecrets.includes(secret)) this.redactSecrets.push(secret);
  }

  log(line) {
    const stamped = `[${new Date().toISOString()}] ${line}`;
    fs.appendFileSync(this.logPath, stamped + '\n');
    // eslint-disable-next-line no-console
    console.log(stamped);
  }

  currentPhase() {
    return this.phases[this.phases.length - 1];
  }

  startPhase(id, title) {
    const phase = { id, title, startedAt: new Date().toISOString(), steps: [], status: null, error: null, notes: [] };
    this.phases.push(phase);
    this.log(`=== PHASE ${id}: ${title} ===`);
    return phase;
  }

  step(name, details = {}, status = STATUS.EXECUTED) {
    const phase = this.currentPhase();
    const step = { name, status, details };
    phase.steps.push(step);
    this.log(`  [${status}] ${name}${Object.keys(details).length ? ' :: ' + safeJsonStringify(details, 0) : ''}`);
    return step;
  }

  note(text) {
    const phase = this.currentPhase();
    if (phase) {
      phase.notes.push(text);
      this.log(`  note: ${text}`);
    }
  }

  blocker(text) {
    this.blockers.push(text);
    this.log(`  BLOCKER: ${text}`);
  }

  endPhase(status = STATUS.EXECUTED, error = null) {
    const phase = this.currentPhase();
    phase.status = status;
    phase.error = error ? String(error && error.stack ? error.stack : error) : null;
    phase.finishedAt = new Date().toISOString();
    const failed = phase.steps.filter((s) => s.status === STATUS.FAILED).length;
    this.log(`=== PHASE ${phase.id}: ${status}${failed ? ` (${failed} failed steps)` : ''} ===`);
    return phase;
  }

  async runPhase(id, title, fn) {
    this.startPhase(id, title);
    try {
      await fn(this);
      this.endPhase(STATUS.EXECUTED);
      return STATUS.EXECUTED;
    } catch (err) {
      if (err && err.isSkip) {
        this.step('phase skipped', { reason: err.message }, STATUS.SKIPPED);
        this.blocker(`${id}: ${err.message}`);
        this.endPhase(STATUS.SKIPPED);
        return STATUS.SKIPPED;
      }
      this.step('unhandled phase error', { error: String(err && err.message ? err.message : err) }, STATUS.FAILED);
      this.endPhase(STATUS.FAILED, err);
      return STATUS.FAILED;
    }
  }

  counts() {
    const phase = (p) => this.phases.filter((x) => x.status === p).length;
    const steps = this.phases.flatMap((p) => p.steps);
    return {
      phasesExecuted: phase(STATUS.EXECUTED),
      phasesSkipped: phase(STATUS.SKIPPED),
      phasesFailed: phase(STATUS.FAILED),
      stepsExecuted: steps.filter((s) => s.status === STATUS.EXECUTED).length,
      stepsSkipped: steps.filter((s) => s.status === STATUS.SKIPPED).length,
      stepsFailed: steps.filter((s) => s.status === STATUS.FAILED).length,
    };
  }

  finish(extra = {}) {
    this.finishedAt = new Date().toISOString();
    const counts = this.counts();
    const report = {
      harness: this.name,
      startedAt: this.startedAt,
      finishedAt: this.finishedAt,
      counts,
      blockers: this.blockers,
      phases: this.phases,
      ...extra,
    };
    fs.writeFileSync(this.jsonPath, safeJsonStringify(report, 2, this.redactSecrets));
    const lines = [];
    lines.push(`NEXUS two-client call harness: ${counts.phasesFailed ? 'FAILED' : 'OK'}`);
    lines.push(`started=${this.startedAt} finished=${this.finishedAt}`);
    lines.push(
      `phases: ${counts.phasesExecuted} executed, ${counts.phasesSkipped} skipped, ${counts.phasesFailed} failed; ` +
        `steps: ${counts.stepsExecuted} executed, ${counts.stepsSkipped} skipped, ${counts.stepsFailed} failed`,
    );
    for (const p of this.phases) {
      lines.push(`- ${p.status.padEnd(8)} ${p.id}: ${p.title} (${p.steps.length} steps)`);
      for (const b of this.blockers.filter((b) => b.startsWith(`${p.id}:`))) lines.push(`    blocker: ${b}`);
    }
    if (this.blockers.length) {
      lines.push('blockers:');
      for (const b of this.blockers) lines.push(`- ${b}`);
    }
    lines.push(`log: ${this.logPath}`);
    lines.push(`report: ${this.jsonPath}`);
    fs.writeFileSync(this.summaryPath, lines.join('\n') + '\n');
    this.log(lines.join('\n'));
    return { report, counts, exitCode: counts.phasesFailed > 0 || counts.stepsFailed > 0 ? 1 : 0 };
  }
}

// Small assertion helper that records a FAILED step instead of throwing, so a
// phase can keep collecting evidence after one failed check.
export function check(report, name, condition, details = {}) {
  if (condition) {
    report.step(name, details, STATUS.EXECUTED);
    return true;
  }
  report.step(name, { ...details, verdict: 'assertion failed' }, STATUS.FAILED);
  return false;
}

