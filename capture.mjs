// Capture a web page as a steady JPEG stream on stdout, for piping into ffmpeg.
// Usage: node capture.mjs <pageUrl> [fps] [width] [height]
// Talks Chrome DevTools Protocol over the built-in WebSocket (no npm deps).
import fs from 'node:fs';
const BEAT = process.env.BEAT_FILE || '/tmp/frame.beat';
const CAPTURE_TIMEOUT_MS = Number(process.env.CAPTURE_TIMEOUT_MS || 5000);
// run.sh launches Chrome on the board URL before the window opens, so the page
// is already loaded and populated when capture starts. SKIP_NAV makes this
// process attach to that page instead of reloading it, and the ready gate
// starts the pipe as soon as the numbers are on screen instead of after a
// fixed sleep.
const SKIP_NAV = process.env.SKIP_NAV === '1';
const READY_TIMEOUT_MS = Number(process.env.READY_TIMEOUT_MS || 20000);

const url = process.argv[2] || 'https://egx-pulse.pages.dev/board';
const fps = Number(process.argv[3] || 3);
const W = Number(process.argv[4] || 1920);
const H = Number(process.argv[5] || 1080);
const PORT = process.env.CDP_PORT || 9222;
const DPR = Number(process.env.DPR || 1);
// Minimum gap between captures. The capture loop runs free of the output
// cadence: it grabs a frame as soon as the browser can produce one, and the
// writer below decides how many of those reach the pipe. Tying the capture
// sleep to fps made the real rate 1/(capture_time + 1000/fps), which is why a
// 4 fps setting measured ~2.9 fps on the runner.
const CAPTURE_GAP_MS = Number(process.env.CAPTURE_GAP_MS || 40);

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// A screenshot that never settles used to freeze the stream forever: the
// write loop kept re-sending the last frame, so the RTMP feed stayed up
// showing an old picture and nothing ever exited. Every CDP call now has a
// deadline, and a blown deadline is fatal so run.sh restarts the pipeline.
function withTimeout(promise, ms, label) {
  let t;
  const guard = new Promise((_, reject) => {
    t = setTimeout(() => reject(new Error(label + ' timed out after ' + ms + 'ms')), ms);
  });
  return Promise.race([promise, guard]).finally(() => clearTimeout(t));
}

function beat() {
  try { fs.writeFileSync(BEAT, String(Date.now())); } catch (e) { /* beat is best effort */ }
}

async function findTarget() {
  for (let i = 0; i < 60; i++) {
    try {
      const r = await fetch(`http://127.0.0.1:${PORT}/json/list`);
      const list = await r.json();
      const page = list.find((t) => t.type === 'page' && t.webSocketDebuggerUrl);
      if (page) return page;
    } catch (e) { /* chrome not up yet */ }
    await sleep(500);
  }
  throw new Error('no CDP page target');
}

const target = await findTarget();
const ws = new WebSocket(target.webSocketDebuggerUrl);
let nextId = 1;
const pending = new Map();

function send(method, params = {}) {
  const id = nextId++;
  ws.send(JSON.stringify({ id, method, params }));
  return new Promise((resolve, reject) => pending.set(id, { resolve, reject }));
}

ws.addEventListener('message', (ev) => {
  let msg;
  try { msg = JSON.parse(ev.data); } catch { return; }
  if (msg.id && pending.has(msg.id)) {
    const p = pending.get(msg.id);
    pending.delete(msg.id);
    if (msg.error) p.reject(new Error(msg.error.message)); else p.resolve(msg.result);
  } else if (msg.method === 'Page.javascriptDialogOpening') {
    send('Page.handleJavaScriptDialog', { accept: true }).catch(() => {});
  } else if (msg.method === 'Inspector.targetCrashed') {
    process.stderr.write('TARGET_CRASHED\n');
    process.exit(3);
  }
});

await new Promise((res, rej) => {
  ws.addEventListener('open', res, { once: true });
  ws.addEventListener('error', rej, { once: true });
});

await send('Page.enable');
await send('Runtime.enable');
await send('Emulation.setDeviceMetricsOverride', { width: W, height: H, deviceScaleFactor: DPR, mobile: false });
const probe = `(() => {
  let rows = 0, digits = 0;
  rows = document.querySelectorAll('.c.nm').length;
  document.querySelectorAll('.blk').forEach(b => { for (const c of b.children) { if (/[0-9]/.test((c.textContent || '').trim())) digits++; } });
  return JSON.stringify({ rows, digits, url: location.href });
})()`;
async function readyState() {
  try {
    const r = await withTimeout(send('Runtime.evaluate', { expression: probe, returnByValue: true }), 4000, 'probe');
    return JSON.parse(r.result.value);
  } catch (e) { return { rows: 0, digits: 0, url: '' }; }
}
const isReady = (st) => st && st.rows > 0 && st.digits > 0;

// A pre-warmed page is captured as it stands; anything else gets a fresh load.
let st = { rows: 0, digits: 0, url: '' };
if (SKIP_NAV) st = await readyState();
if (!isReady(st)) {
  await send('Page.navigate', { url });
  const t0 = Date.now();
  while (Date.now() - t0 < READY_TIMEOUT_MS) {
    st = await readyState();
    if (isReady(st)) break;
    await sleep(200);
  }
  process.stderr.write(`loaded in ${Date.now() - t0}ms ready=${isReady(st)} rows=${st.rows} digits=${st.digits}\n`);
} else {
  process.stderr.write(`pre-warmed page reused rows=${st.rows} digits=${st.digits}\n`);
}
// Re-assert the viewport after navigation: the page's own viewport meta can
// otherwise shrink the captured surface.
await send('Emulation.setDeviceMetricsOverride', { width: W, height: H, deviceScaleFactor: DPR, mobile: false });
await sleep(300);

// Refresh the page periodically so a stuck tab never freezes the stream.
// While the tab reloads, the last good frame keeps going out instead of a
// white page, so viewers never see the ~1.5s hole a reload leaves behind.
let holdLast = false;
setInterval(async () => {
  const before = written;
  holdLast = true;
  try {
    await withTimeout(send('Page.reload', { ignoreCache: false }), 8000, 'Page.reload');
    const t0 = Date.now();
    while (Date.now() - t0 < READY_TIMEOUT_MS) {
      const s2 = await readyState();
      if (isReady(s2)) break;
      await sleep(150);
    }
  } catch (e) {
    process.stderr.write('reload: ' + e.message + '\n');
  }
  await sleep(200);
  holdLast = false;
  process.stderr.write(`reload done in ${written - before} frames held\n`);
}, 20 * 60 * 1000);

ws.addEventListener('close', () => {
  process.stderr.write('CDP_CLOSED\n');
  process.exit(4);
});

// Two loops: capture as fast as the browser allows, and write exactly `fps`
// frames per second to stdout. When a capture is slower than the cadence the
// last frame is written again, so the pipe stays in step with the wall clock
// (ffmpeg reads it at a constant -framerate and the stream never drifts).
let latest = null;
let captures = 0;
let written = 0;

let captureErrors = 0;
const startedAt = Date.now();

async function captureLoop() {
  while (true) {
    try {
      const shot = await withTimeout(send('Page.captureScreenshot', {
        format: 'jpeg', quality: 72, fromSurface: true, captureBeyondViewport: false,
        optimizeForSpeed: true,
      }), CAPTURE_TIMEOUT_MS, 'Page.captureScreenshot');
      if (!holdLast) latest = Buffer.from(shot.data, 'base64');
      captures++;
      captureErrors = 0;
      beat();
      if (captures % 60 === 0) {
        const secs = (Date.now() - startedAt) / 1000;
        process.stderr.write(`captured=${captures} written=${written} capfps=${(captures / secs).toFixed(2)} outfps=${(written / secs).toFixed(2)}\n`);
      }
      await sleep(CAPTURE_GAP_MS);
    } catch (e) {
      captureErrors++;
      process.stderr.write(`capture error (${captureErrors}): ${e.message}\n`);
      // One hung screenshot is enough to stop the picture; exit so run.sh
      // restarts Chrome and the pipeline instead of limping on a dead tab.
      if (/timed out/.test(e.message)) { process.stderr.write('CAPTURE_TIMEOUT\n'); process.exit(5); }
      if (captureErrors >= 5) { process.stderr.write('CAPTURE_ERRORS\n'); process.exit(6); }
      await sleep(500);
    }
  }
}

const interval = Math.max(100, Math.round(1000 / fps));
let next = Date.now();
async function writeLoop() {
  while (true) {
    if (latest) {
      written++;
      if (!process.stdout.write(latest)) {
        await new Promise((r) => process.stdout.once('drain', r));
      }
    }
    next += interval;
    const wait = next - Date.now();
    if (wait > 0) await sleep(wait);
    else if (wait < -2000) next = Date.now();
  }
}

captureLoop();
writeLoop();
