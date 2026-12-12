// Browser driver for the two-client call harness.
//
// Two independent browser contexts (separate cookies/storage = separate
// "devices") run the official livekit-client SDK in a real Chromium/Edge,
// publish fake-camera/fake-microphone media into a real LiveKit SFU, and
// subscribe to each other. Audio is measured with WebAudio RMS and video with
// canvas pixel sampling, so "media works" means decoded frames, not events.
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { createRequire } from 'node:module';

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
};

const FAKE_MEDIA_ARGS = [
  // Real Chromium fake capture devices: the publisher really encodes WebRTC
  // audio/video; only the mic/camera source is synthetic, which is what makes
  // the test headless and deterministic without stubbing the media stack.
  '--use-fake-device-for-media-stream',
  '--use-fake-ui-for-media-stream',
  '--autoplay-policy=no-user-gesture-required',
  '--allow-loopback-in-peer-connection',
  '--disable-features=WebRtcHideLocalIpsWithMdns,HardwareMediaKeyHandling',
  '--no-sandbox',
];

export function findBrowser() {
  const candidates = [
    process.env.BROWSER_PATH,
    'C:\\Program Files (x86)\\Microsoft\\Edge\\Application\\msedge.exe',
    'C:\\Program Files\\Microsoft\\Edge\\Application\\msedge.exe',
    'C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe',
    'C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe',
    '/usr/bin/google-chrome',
    '/usr/bin/chromium',
    '/usr/bin/chromium-browser',
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
  ].filter(Boolean);
  for (const c of candidates) {
    try {
      if (fs.existsSync(c)) return c;
    } catch {
      /* ignore */
    }
  }
  return null;
}

function detectNpmDir() {
  if (process.env.NPM_DIR) return process.env.NPM_DIR;
  const root = process.env.HARNESS_ROOT;
  if (root) return path.join(root, 'npm');
  return path.resolve('node_modules');
}

export function startStaticServer(webDir) {
  const npmDir = detectNpmDir();
  const sdkDir = path.join(npmDir, 'node_modules', 'livekit-client', 'dist');
  const server = http.createServer((req, res) => {
    let pathname;
    try {
      pathname = decodeURIComponent(new URL(req.url, 'http://harness.local').pathname);
    } catch {
      res.writeHead(400);
      res.end('bad request');
      return;
    }
    let file;
    if (pathname.startsWith('/sdk/')) {
      file = path.join(sdkDir, pathname.slice('/sdk/'.length));
    } else {
      file = path.join(webDir, pathname === '/' ? 'client.html' : pathname);
    }
    // Keep the server inside the two allowed roots.
    const allowed = [path.resolve(webDir), path.resolve(sdkDir)];
    const resolved = path.resolve(file);
    if (!allowed.some((a) => resolved === a || resolved.startsWith(a + path.sep))) {
      res.writeHead(403);
      res.end('forbidden');
      return;
    }
    if (!fs.existsSync(resolved) || !fs.statSync(resolved).isFile()) {
      res.writeHead(404);
      res.end('not found');
      return;
    }
    res.writeHead(200, { 'Content-Type': MIME[path.extname(resolved)] || 'application/octet-stream' });
    fs.createReadStream(resolved).pipe(res);
  });
  return new Promise((resolve) => {
    server.listen(0, '127.0.0.1', () => {
      resolve({ server, port: server.address().port, origin: `http://127.0.0.1:${server.address().port}` });
    });
  });
}

export async function launchBrowser() {
  const npmDir = detectNpmDir();
  const require = createRequire(path.join(npmDir, 'noop.cjs'));
  const { chromium } = require('playwright-core');
  const executablePath = findBrowser();
  if (!executablePath) throw new Error('no Chromium/Edge browser found (set BROWSER_PATH)');
  const browser = await chromium.launch({ executablePath, headless: true, args: FAKE_MEDIA_ARGS });
  return { browser, chromium, executablePath };
}

export async function newClientPage(browser, origin, label) {
  const context = await browser.newContext({ permissions: ['camera', 'microphone'] });
  const page = await context.newPage();
  const consoleLog = [];
  page.on('console', (m) => consoleLog.push(`[${label} ${m.type()}] ${m.text()}`));
  page.on('pageerror', (e) => consoleLog.push(`[${label} pageerror] ${e.message}`));
  const requests = [];
  page.on('request', (r) => {
    let postData = null;
    try {
      postData = r.postData();
    } catch {
      /* not all requests expose postData */
    }
    requests.push({ method: r.method(), url: r.url(), postData });
  });
  await page.goto(`${origin}/client.html`, { waitUntil: 'load', timeout: 30000 });
  await page.waitForFunction(() => !!window.__h, null, { timeout: 30000 });
  return { label, context, page, consoleLog, requests };
}

export async function waitUntil(page, fn, { timeoutMs = 30000, pollMs = 200, arg = null } = {}) {
  await page.waitForFunction(fn, arg, { timeout: timeoutMs, polling: pollMs });
}

export async function pageCall(page, method, arg) {
  if (arg === undefined) return page.evaluate((m) => window.__h[m](), method);
  return page.evaluate(
    ({ m, a }) => window.__h[m](a),
    { m: method, a: arg },
  );
}

export async function snapshot(page) {
  return page.evaluate(() => ({
    summary: window.__h.summary(),
    metrics: window.__h.metrics(),
    events: window.__h.events(),
    e2ee: window.__h.e2eeStatus(),
  }));
}

export async function waitForRemoteTracks(page, { timeoutMs = 45000, minAudio = 1, minVideo = 1 } = {}) {
  await waitUntil(
    page,
    ({ minAudio, minVideo }) => {
      const m = window.__h.metrics();
      return Object.keys(m.audio).length >= minAudio && Object.keys(m.video).length >= minVideo;
    },
    { timeoutMs, arg: { minAudio, minVideo } },
  );
}

// Wait until decoded output is actually flowing (not just track-subscribed
// events): a non-silent remote audio RMS and non-black remote video frames.
// Headless Chromium can take a moment to start the remote video renderer, so
// phases that must prove media wait here before sampling.
export async function waitForDecodedMedia(page, { timeoutMs = 30000, minFrames = 3, minRms = 0.005 } = {}) {
  await waitUntil(
    page,
    ({ minFrames, minRms }) => {
      const m = window.__h.metrics();
      const audio = Object.values(m.audio)[0];
      const video = Object.values(m.video)[0];
      return !!audio && !!video && audio.meanRms > minRms && video.nonBlackFrames > minFrames;
    },
    { timeoutMs, arg: { minFrames, minRms } },
  );
}

// Collect a metric window and return its summary.
export async function sampleMedia(page, { durationMs = 3000, pollMs = 250 } = {}) {
  const samples = [];
  const deadline = Date.now() + durationMs;
  while (Date.now() < deadline) {
    samples.push(await page.evaluate(() => window.__h.metrics()));
    await new Promise((r) => setTimeout(r, pollMs));
  }
  const summarize = (key) => {
    const out = {};
    for (const s of samples) {
      for (const [identity, v] of Object.entries(s[key])) {
        if (!out[identity]) out[identity] = { rms: [], frames: [], nonBlack: [], means: [] };
        if (key === 'audio') out[identity].rms.push(v.meanRms);
        else {
          out[identity].frames.push(v.frames);
          out[identity].nonBlack.push(v.nonBlackFrames);
          out[identity].means.push(v.lastMean);
        }
      }
    }
    const result = {};
    for (const [identity, v] of Object.entries(out)) {
      if (key === 'audio') {
        const values = v.rms;
        result[identity] = {
          samples: values.length,
          maxMeanRms: Math.max(0, ...values),
          lastMeanRms: values[values.length - 1] || 0,
        };
      } else {
        const frames = v.frames[v.frames.length - 1] || 0;
        const nonBlack = v.nonBlack[v.nonBlack.length - 1] || 0;
        const means = v.means.filter((x) => typeof x === 'number');
        result[identity] = {
          samples: v.frames.length,
          frames,
          nonBlackFrames: nonBlack,
          maxMeanBrightness: Math.max(0, ...means),
        };
      }
    }
    return result;
  };
  return { audio: summarize('audio'), video: summarize('video') };
}

