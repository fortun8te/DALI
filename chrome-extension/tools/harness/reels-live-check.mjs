// Live Instagram Reels check of the REAL extension. Opt-in and manual: it
// loads public instagram.com/reels/ (logged out, never signs in, never
// interacts beyond the cookie choice, unmute, a seek and wheel scrolls) in a
// disposable, muted, headless Chrome for Testing with its own temporary
// profile. Personal Chrome and the DALI app are never touched: the extension
// copy talks to a fake beacon on a random local port. Not part of the gate,
// because it depends on a third-party site.
//
// Usage: node chrome-extension/tools/harness/reels-live-check.mjs \
//          --chrome "/path/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing" \
//          [--delay 1000] [--swipes 2] [--output result.json]
// Exits non-zero when the delayed picture does not hold across a loop or a swipe.
import { spawn } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync, existsSync, rmSync, cpSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import http from 'node:http';

const arg = (name, fallback) => {
  const i = process.argv.indexOf('--' + name);
  return i > 0 ? process.argv[i + 1] : fallback;
};
const CHROME = arg('chrome');
const DELAY = Number(arg('delay', 1000));
const SWIPES = Number(arg('swipes', 2)); // logged out, the feed stops autoplaying after about three Reels
const OUTPUT = resolve(arg('output', 'reels-live-check.json'));
const DEBUG = process.argv.includes('--debug');
if (!CHROME || !CHROME.includes('Google Chrome for Testing')) {
  console.error('Pass --chrome with a separate Google Chrome for Testing executable.');
  process.exit(2);
}
const sleep = ms => new Promise(r => setTimeout(r, ms));
const EXT_SRC = resolve(dirname(fileURLToPath(import.meta.url)), '../..');

const root = mkdtempSync(join(tmpdir(), 'dali-reels-live-'));
const ext = join(root, 'extension');
const manifest = JSON.parse(readFileSync(join(EXT_SRC, 'manifest.json'), 'utf8'));
for (const name of ['manifest.json', 'background.js', 'content.js', 'beacon.js', ...Object.values(manifest.icons)]) {
  cpSync(join(EXT_SRC, name), join(ext, name));
}
const server = http.createServer((req, res) => {
  res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
  res.end(JSON.stringify({ app: 'DALI', protocolVersion: 1, streaming: true, delayMs: DELAY }));
});
await new Promise(r => server.listen(0, '127.0.0.1', r));
const beaconFile = join(ext, 'beacon.js');
const beaconSource = readFileSync(beaconFile, 'utf8');
if (beaconSource.split('http://127.0.0.1:3697/').length !== 2) throw new Error('beacon endpoint not found exactly once');
writeFileSync(beaconFile, beaconSource.replace('http://127.0.0.1:3697/', `http://127.0.0.1:${server.address().port}/beacon/`));

const profile = join(root, 'profile');
const browser = spawn(CHROME, ['--headless=new', '--mute-audio', '--no-first-run', '--no-default-browser-check',
  '--autoplay-policy=no-user-gesture-required', '--remote-debugging-port=0', '--user-data-dir=' + profile,
  '--enable-unsafe-extension-debugging', '--window-size=1280,900', 'about:blank'], { stdio: 'ignore' });

const result = { delayMs: DELAY, build: null, checks: {}, steps: [] };
let ws;
try {
  let port;
  for (let i = 0; i < 200 && !port; i++) {
    await sleep(100);
    const f = join(profile, 'DevToolsActivePort');
    if (existsSync(f)) port = readFileSync(f, 'utf8').split('\n')[0];
  }
  if (!port) throw new Error('testing browser did not start');
  const version = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
  ws = new WebSocket(version.webSocketDebuggerUrl);
  await new Promise((ok, fail) => { ws.onopen = ok; ws.onerror = fail; });
  let nextId = 0;
  const pending = new Map();
  const events = [];
  ws.onmessage = (m) => {
    const d = JSON.parse(m.data);
    if (d.id && pending.has(d.id)) { pending.get(d.id)(d); pending.delete(d.id); } else events.push(d);
  };
  const send = (method, params = {}, sessionId) => new Promise((ok, fail) => {
    const id = ++nextId;
    pending.set(id, d => d.error ? fail(new Error(method + ': ' + JSON.stringify(d.error))) : ok(d.result));
    ws.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
  });

  await send('Extensions.loadUnpacked', { path: ext });
  const { targetId } = await send('Target.createTarget', { url: 'about:blank' });
  const { sessionId: s } = await send('Target.attachToTarget', { targetId, flatten: true });
  await send('Page.enable', {}, s);
  await send('Runtime.enable', {}, s);
  await send('Emulation.setFocusEmulationEnabled', { enabled: true }, s);
  const page = async (expression) => {
    const r = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true }, s);
    if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails));
    return r.result.value;
  };
  // The content script's isolated world in the top frame.
  const extensionContext = () => {
    const gone = new Set(events.filter(e => e.method === 'Runtime.executionContextDestroyed').map(e => e.params.executionContextId));
    const worlds = events.filter(e => e.method === 'Runtime.executionContextCreated' && e.sessionId === s &&
      e.params.context.name === manifest.name && e.params.context.auxData?.frameId === targetId &&
      !gone.has(e.params.context.id));
    return worlds.at(-1)?.params.context.id;
  };
  const inExtension = async (expression) => {
    const contextId = extensionContext();
    if (!contextId) return null;
    const r = await send('Runtime.evaluate', { expression, contextId, returnByValue: true, awaitPromise: true }, s);
    if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails));
    return r.result.value;
  };
  const STATE = `(() => { const d = window.__daliSync; const S = d.S, p = S.pipeline, now = performance.now();
    const vids = [...document.querySelectorAll('video')];
    return { build: d.build, reason: S.reason,
      pipe: p && !p.detached ? { video: vids.indexOf(p.video), armed: p.armed, eff: Math.round(p.eff), gen: p.gen,
        shownAgo: p.current ? Math.round(now - p.current.t) : null } : null,
      hiddenOthers: vids.filter(v => v.style.visibility === 'hidden' && !(p && p.video === v && p.armed)).length,
      overlays: document.querySelectorAll('canvas.${'dali-sync-overlay'}').length }; })()`;
  const SAMPLE = `(() => { window.__smp = []; clearInterval(window.__smpT); window.__smpT = setInterval(() => {
    const p = window.__daliSync.S.pipeline, now = performance.now();
    window.__smp.push(p && !p.detached ? { armed: p.armed, age: p.current ? now - p.current.t : null, eff: p.eff, gen: p.gen,
      video: [...document.querySelectorAll('video')].indexOf(p.video) } : { armed: false }); }, 40); return true; })()`;
  const samples = () => inExtension(`(() => { clearInterval(window.__smpT); return window.__smp; })()`);
  const snap = async (label) => {
    const st = await inExtension(STATE);
    result.steps.push({ label, ...st });
    console.log(label, JSON.stringify(st));
    return st;
  };
  const clickLabel = (label) => page(`(() => { const svg = [...document.querySelectorAll('svg[aria-label]')]
    .find(s => s.getAttribute('aria-label') === ${JSON.stringify(label)});
    const el = svg && (svg.closest('button,[role=button]') || svg.parentElement); if (!el) return false; el.click(); return true; })()`);

  await send('Page.navigate', { url: 'https://www.instagram.com/reels/' }, s);
  await sleep(6000);
  // EU consent sheet on a fresh profile: take the minimal choice.
  await page(`(() => { const el = [...document.querySelectorAll('button,[role=button]')]
    .find(e => e.textContent.trim() === 'Decline optional cookies'); if (el) el.click(); return !!el; })()`);
  if (DEBUG) {
    // The extension's own log ('[DALISync] ...') plus the page's media events.
    for (let i = 0; i < 50 && !extensionContext(); i++) await sleep(100);
    await inExtension(`chrome.storage.local.set({ debug: true }).then(() => true)`);
    await page(`(() => { window.__mlog = []; for (const t of ['play','pause','ended','seeking','seeked','emptied','loadstart'])
      document.addEventListener(t, e => { const v = e.target; if (v.tagName === 'VIDEO') window.__mlog.push([Math.round(performance.now()), t,
        [...document.querySelectorAll('video')].indexOf(v), +v.currentTime.toFixed(3), +v.duration.toFixed(3), v.ended, v.paused]); }, true); return true; })()`);
  }
  // Wait for the first Reel to autoplay; start it like a click would if not.
  const playing = `[...document.querySelectorAll('video')].some(v => !v.paused)`;
  for (let i = 0; i < 50 && !(await page(playing)); i++) await sleep(200);
  if (!(await page(playing))) {
    await page(`(() => { const v = [...document.querySelectorAll('video')]
      .sort((a, b) => Math.abs(a.getBoundingClientRect().top) - Math.abs(b.getBoundingClientRect().top))[0];
      if (v) v.play(); return !!v; })()`);
    await sleep(1000);
  }
  result.unmuted = await clickLabel('Audio is muted');
  await sleep(DELAY + 2500);
  const steady = await snap('steady');
  result.build = steady.build;
  result.checks.steadyDelayed = !!(steady.pipe && steady.pipe.armed && Math.abs(steady.pipe.shownAgo - DELAY) <= 100);

  // The clip's own loop: start 2.5 s before its end and let Instagram wrap it.
  await page(`(() => { const v = [...document.querySelectorAll('video')].find(v => !v.paused); v.currentTime = v.duration - 2.5; return true; })()`);
  await sleep(DELAY + 800);
  const beforeLoop = await snap('before-loop');
  await inExtension(SAMPLE);
  await sleep(2500 + DELAY + 1000);
  const loop = await samples();
  const afterLoop = await snap('after-loop');
  if (DEBUG) {
    result.loopMedia = await page(`window.__mlog.splice(0)`);
    result.loopLog = events.filter(e => e.method === 'Runtime.consoleAPICalled' && e.sessionId === s)
      .map(e => e.params.args.map(a => a.value ?? a.description).join(' ')).filter(t => t.startsWith('[DALISync]')).slice(-40);
  }
  const loopAges = loop.filter(x => x.age != null).map(x => x.age);
  result.loop = { samples: loop.length, gens: [...new Set(loop.map(x => x.gen))], unarmed: loop.filter(x => !x.armed).length,
    minAge: Math.round(Math.min(...loopAges)), maxAge: Math.round(Math.max(...loopAges)) };
  result.checks.loopContinuous = !!(beforeLoop.pipe && afterLoop.pipe && result.loop.unarmed === 0 &&
    result.loop.gens.length === 1 && afterLoop.pipe.gen === beforeLoop.pipe.gen &&
    loopAges.length > 0.9 * loop.length && loopAges.every(a => Math.abs(a - DELAY) <= 100));

  result.swipes = [];
  for (let n = 1; n <= SWIPES; n++) {
    const before = await inExtension(STATE);
    await inExtension(SAMPLE);
    await send('Input.dispatchMouseEvent', { type: 'mouseWheel', x: 640, y: 400, deltaX: 0, deltaY: 700 }, s);
    await sleep(DELAY + 2000);
    const trace = await samples();
    const after = await snap('swipe-' + n);
    const firstArmedNew = trace.findIndex(x => x.armed && x.video !== before.pipe?.video);
    const settledAges = trace.slice(-10).filter(x => x.age != null).map(x => x.age);
    const swipe = { from: before.pipe?.video, to: after.pipe?.video, armedAfterMs: firstArmedNew < 0 ? null : firstArmedNew * 40,
      freshDelay: firstArmedNew < 0 ? null : Math.round(trace[firstArmedNew].eff),
      settledAge: settledAges.length ? Math.round(settledAges.reduce((a, b) => a + b) / settledAges.length) : null,
      overlays: after.overlays, hiddenOthers: after.hiddenOthers };
    result.swipes.push(swipe);
    console.log('swipe', n, JSON.stringify(swipe));
  }
  result.checks.swipesInSync = result.swipes.length === SWIPES && result.swipes.every(w =>
    w.to !== w.from && w.armedAfterMs != null && w.armedAfterMs <= 600 && w.freshDelay === DELAY &&
    Math.abs(w.settledAge - DELAY) <= 100 && w.overlays === 1 && w.hiddenOthers === 0);
  result.pageErrors = events.filter(e => e.method === 'Runtime.exceptionThrown' && e.sessionId === s &&
    String(e.params.exceptionDetails.url || '').startsWith('chrome-extension://')).map(e => e.params.exceptionDetails.text);
  result.checks.noExtensionErrors = result.pageErrors.length === 0;
} catch (error) {
  result.error = String(error && error.stack || error);
} finally {
  result.pass = !result.error && Object.values(result.checks).length === 4 && Object.values(result.checks).every(Boolean);
  writeFileSync(OUTPUT, JSON.stringify(result, null, 2) + '\n');
  console.log(JSON.stringify({ pass: result.pass, checks: result.checks, loop: result.loop, error: result.error }));
  try { ws && ws.close(); } catch { /* ignore */ }
  browser.kill('SIGTERM');
  await sleep(1500);
  if (browser.exitCode === null) browser.kill('SIGKILL');
  server.closeAllConnections();
  server.close();
  await sleep(500);
  try { rmSync(root, { recursive: true, force: true }); } catch { /* ignore */ }
  process.exit(result.pass ? 0 : 1);
}
