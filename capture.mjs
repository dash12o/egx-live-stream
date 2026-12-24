// Capture a web page as a steady JPEG stream on stdout, for piping into ffmpeg.
// Usage: node capture.mjs <pageUrl> [fps] [width] [height]
// Talks Chrome DevTools Protocol over the built-in WebSocket (no npm deps).
const url = process.argv[2] || 'https://egx-pulse.pages.dev/board';
const fps = Number(process.argv[3] || 3);
const W = Number(process.argv[4] || 1920);
const H = Number(process.argv[5] || 1080);
const PORT = process.env.CDP_PORT || 9222;
const DPR = Number(process.env.DPR || 1);

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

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
await send('Page.navigate', { url });
await sleep(6000); // let the app boot and fetch prices
// Re-assert the viewport after navigation: the page's own viewport meta can
// otherwise shrink the captured surface.
await send('Emulation.setDeviceMetricsOverride', { width: W, height: H, deviceScaleFactor: DPR, mobile: false });
await sleep(1500);

// Refresh the page periodically so a stuck tab never freezes the stream.
setInterval(() => {
  send('Page.reload', { ignoreCache: false }).catch(() => {});
}, 20 * 60 * 1000);

ws.addEventListener('close', () => {
  process.stderr.write('CDP_CLOSED\n');
  process.exit(4);
});

// Screencast: the browser pushes a JPEG each time the page changes, which is
// far cheaper than repeated Page.captureScreenshot and gives a smooth picture.
let screencastOn = false;
let scFrames = 0;
ws.addEventListener('message', (ev) => {
  let msg;
  try { msg = JSON.parse(ev.data); } catch { return; }
  if (msg.method !== 'Page.screencastFrame') return;
  const p = msg.params || {};
  try {
    latest = Buffer.from(p.data, 'base64');
    scFrames++;
    captures++;
    if (scFrames % 100 === 0) process.stderr.write(`screencast=${scFrames} written=${written}\n`);
  } catch (e) { /* ignore bad frame */ }
  send('Page.screencastFrameAck', { sessionId: p.sessionId }).catch(() => {});
});

async function startScreencast() {
  try {
    await send('Page.startScreencast', {
      format: 'jpeg', quality: 60, maxWidth: W, maxHeight: H, everyNthFrame: 1,
    });
    screencastOn = true;
    process.stderr.write('screencast started\n');
  } catch (e) {
    process.stderr.write('screencast failed: ' + e.message + '\n');
  }
}

// Two loops: capture as fast as the browser allows, and write exactly `fps`
// frames per second to stdout. When a capture is slower than the cadence the
// last frame is written again, so the pipe stays in step with the wall clock
// (ffmpeg reads it at a constant -framerate and the stream never drifts).
let latest = null;
let captures = 0;
let written = 0;

async function captureLoop() {
  while (true) {
    try {
      const shot = await send('Page.captureScreenshot', {
        format: 'jpeg', quality: 60, fromSurface: true, captureBeyondViewport: false,
      });
      latest = Buffer.from(shot.data, 'base64');
      captures++;
      if (captures % 60 === 0) process.stderr.write(`captured=${captures} written=${written} mode=screenshot\n`);
      await sleep(Math.max(80, Math.round(1000 / fps)));
    } catch (e) {
      process.stderr.write('capture error: ' + e.message + '\n');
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

startScreencast().then(() => {
  setTimeout(() => { if (scFrames === 0) { process.stderr.write('no screencast frames, falling back to screenshots\n'); screencastOn = false; captureLoop(); } }, 4000);
});
writeLoop();
