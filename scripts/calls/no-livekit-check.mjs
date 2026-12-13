// Standalone check: an API process with NO LiveKit configuration must refuse to
// create calls instead of handing out a token that cannot work.
//
// The orchestrator starts a second nexus-mvp instance with NEXUS_LIVEKIT_* unset
// (against its own migrated database, so its dispatcher cannot interfere with the
// main run), runs this script, and passes the JSON result to the main harness.
//
// Env: API_URL_NO_LIVEKIT, MAIL_DIR, REPORT_DIR
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

import { httpJson, loginDevice, registerAccount } from './lib/api.mjs';

const API = process.env.API_URL_NO_LIVEKIT || '';
const MAIL_DIR = process.env.MAIL_DIR || '';
const REPORT_DIR = process.env.REPORT_DIR || '.';
const OUT = process.env.NOLK_RESULT || path.join(REPORT_DIR, 'no-livekit-check.json');

const result = {
  ok: false,
  api: API,
  startedAt: new Date().toISOString(),
  steps: [],
  error: null,
};

function step(name, details = {}, ok = true) {
  result.steps.push({ name, details, ok });
  if (!ok) throw new Error(`step failed: ${name}`);
}

async function main() {
  if (!API) throw new Error('API_URL_NO_LIVEKIT is required');
  if (!MAIL_DIR) throw new Error('MAIL_DIR is required');
  const runId = crypto.randomBytes(4).toString('hex');
  const a = await registerAccount(API, MAIL_DIR, `qanolk${runId}aa`);
  const b = await registerAccount(API, MAIL_DIR, `qanolk${runId}bb`);
  step('accounts created through the no-LiveKit API process', { a: a.userId, b: b.userId });
  const a1 = await loginDevice(API, a, 'No-LiveKit Alice');
  step('device session issued', { device: a1.deviceId });
  const chat = await httpJson(API, 'POST', '/v1/chats/direct', {
    token: a1.token,
    deviceId: a1.deviceId,
    body: { peer_id: b.userId },
  });
  step('direct chat created', { chat: chat.json && chat.json.id }, chat.status === 200);
  const created = await httpJson(API, 'POST', `/v1/chats/${chat.json.id}/calls`, {
    token: a1.token,
    deviceId: a1.deviceId,
    body: { kind: 'audio', client_call_id: crypto.randomUUID() },
  });
  step('call create answers 503', { status: created.status }, created.status === 503);
  step(
    'error code is livekit_unavailable',
    { code: created.json && created.json.code },
    created.json && created.json.code === 'livekit_unavailable',
  );
  step(
    'no token is fabricated in the error body',
    { bodyExcerpt: created.text.slice(0, 200) },
    !created.text.includes('eyJ') && !created.text.includes('"livekit"'),
  );
  result.ok = true;
}

main()
  .catch((e) => {
    result.error = String(e && e.stack ? e.stack : e);
  })
  .finally(() => {
    result.finishedAt = new Date().toISOString();
    fs.mkdirSync(path.dirname(OUT), { recursive: true });
    fs.writeFileSync(OUT, JSON.stringify(result, null, 2));
    // eslint-disable-next-line no-console
    console.log(JSON.stringify(result, null, 2));
    // Do NOT force process.exit() here. On Windows with a piped stdout a forced
    // exit can race libuv's async-close bookkeeping and crash the process with
    // `Assertion failed: !(handle->flags & UV_HANDLE_CLOSING)` / exit
    // -1073740791 (0xC0000409) *after* the result JSON was already written and
    // all six fail-closed checks had passed. Let the loop drain naturally and
    // report the verdict through the exit code instead.
    process.exitCode = result.ok ? 0 : 1;
  });
