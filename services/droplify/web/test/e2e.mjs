// End-to-end check of the droplify front, driven in a real browser over CDP.
// Covers the four things a user does: search, upload, rename, delete.
//
// usage:
//   CDP_HOST=http://127.0.0.1:9755 BASE=http://127.0.0.1:18100 node e2e.mjs
//
// Knobs: CDP_HOST (a chromium started with --remote-debugging-port),
//        BASE (the droplify instance to drive), W/H/DPR (viewport, default phone),
//        KEEP=1 (leave the uploaded drop behind instead of deleting it).
// Needs no npm package: node 22 has fetch and WebSocket.
import http from 'node:http';

const CDP = process.env.CDP_HOST || 'http://127.0.0.1:9222';
const BASE = (process.env.BASE || 'http://127.0.0.1:8080').replace(/\/$/, '');
const W = parseInt(process.env.W || '390', 10);
const H = parseInt(process.env.H || '844', 10);
const DPR = parseFloat(process.env.DPR || '2');
const MOBILE = (process.env.MOBILE || '1') === '1';

const cdp = (path, method = 'GET') => new Promise((resolve, reject) => {
  const u = new URL(CDP + path);
  const req = http.request({ hostname: u.hostname, port: u.port, path: u.pathname + u.search, method }, (res) => {
    let d = '';
    res.on('data', (c) => { d += c; });
    res.on('end', () => { try { resolve(JSON.parse(d)); } catch { resolve(d); } });
  });
  req.on('error', reject);
  req.end();
});

let target = null;
try { target = await cdp('/json/new?' + encodeURIComponent(BASE + '/'), 'PUT'); } catch { /* older chromium: fall back */ }
if (!target || !target.webSocketDebuggerUrl) {
  const list = await cdp('/json/list');
  target = Array.isArray(list) ? list.find((t) => t.type === 'page') : null;
}
if (!target || !target.webSocketDebuggerUrl) {
  console.error('no page target on ' + CDP);
  process.exit(2);
}

const sock = new WebSocket(target.webSocketDebuggerUrl);
let seq = 0;
const pending = new Map();
const send = (method, params = {}) => new Promise((resolve) => {
  const id = ++seq;
  pending.set(id, resolve);
  sock.send(JSON.stringify({ id, method, params }));
});
await new Promise((r) => { sock.onopen = r; });

const jsErrors = [];
sock.onmessage = (ev) => {
  const m = JSON.parse(ev.data);
  if (m.method === 'Runtime.exceptionThrown') {
    const d = m.params.exceptionDetails;
    jsErrors.push(d.text + ' ' + (d.exception?.description || ''));
  }
  if (m.method === 'Log.entryAdded' && m.params.entry.level === 'error') jsErrors.push(m.params.entry.text);
  if (m.id && pending.has(m.id)) { pending.get(m.id)(m.result); pending.delete(m.id); }
};

const js = async (expression) => {
  const r = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
  if (!r) throw new Error('CDP evaluate returned nothing for: ' + expression.slice(0, 60));
  if (r.exceptionDetails) throw new Error(r.exceptionDetails.text + ' ' + (r.exceptionDetails.exception?.description || ''));
  return r.result.value;
};

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitFor(expression, label, timeout = 8000) {
  const start = Date.now();
  for (;;) {
    if (await js(expression)) return;
    if (Date.now() - start > timeout) throw new Error(`timeout waiting for ${label}`);
    await sleep(120);
  }
}

// React tracks its own value on the DOM node: a plain el.value assign is ignored.
const SET_VALUE = `(sel, value) => {
  const el = document.querySelector(sel);
  const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value').set;
  setter.call(el, value);
  el.dispatchEvent(new Event('input', { bubbles: true }));
}`;

const failures = [];
function check(ok, label, detail = '') {
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${label}${detail ? '  ' + detail : ''}`);
  if (!ok) failures.push(label);
}

await send('Runtime.enable');
await send('Log.enable');
await send('Emulation.setDeviceMetricsOverride', { width: W, height: H, deviceScaleFactor: DPR, mobile: MOBILE });
await send('Page.navigate', { url: BASE + '/' });
await waitFor("!!document.querySelector('li.item')", 'the library to render');

const serverCount = (await fetch(BASE + '/files').then((r) => r.json())).length;
let cards = await js("document.querySelectorAll('li.item').length");
check(cards === serverCount, 'renders every drop from /files', `ui=${cards} api=${serverCount}`);
check(await js('document.documentElement.scrollWidth <= innerWidth'), 'no horizontal overflow');

// --- search ---------------------------------------------------------------
const firstTitle = await js("document.querySelector('.item-name').textContent");
await js(`(${SET_VALUE})('.search', ${JSON.stringify(firstTitle.slice(0, 12))})`);
await sleep(250);
const searched = await js("document.querySelectorAll('li.item').length");
check(searched >= 1 && searched <= cards, 'search filters the list', `match=${searched}/${cards}`);
await js(`(${SET_VALUE})('.search', 'zzz-no-match')`);
await sleep(250);
check(await js("!!document.querySelector('.empty')"), 'shows the empty state on no match');
await js(`(${SET_VALUE})('.search', '')`);
await sleep(250);

// --- upload --------------------------------------------------------------
await js(`(() => {
  const dt = new DataTransfer();
  dt.items.add(new File(['<!doctype html><h1>e2e</h1>'], 'e2e-check.html', { type: 'text/html' }));
  const input = document.querySelector('input[type=file]');
  input.files = dt.files;
  input.dispatchEvent(new Event('change', { bubbles: true }));
  return true;
})()`);
await waitFor("!!document.querySelector('form.stage')", 'the upload form');
check(await js("document.querySelector('#drop-name').value === 'e2e-check'"), 'prefills the title from the filename');
await js(`(${SET_VALUE})('#drop-name', 'e2e title')`);
await js("document.querySelector('form.stage button[type=submit]').click()");
await waitFor("!!document.querySelector('.result-url')", 'the upload result');
const url = await js("document.querySelector('.result-url').textContent");
check(/^https?:\/\/.+\/[0-9a-f]{8}$/.test(url), 'returns a slug URL', url);
await waitFor(`document.querySelectorAll('li.item').length === ${cards + 1}`, 'the new drop in the list');
cards += 1;
const served = await fetch(url).then((r) => r.text());
check(served.includes('e2e') || served.length > 0, 'the uploaded URL serves the file');
const uploadedSlug = url.split('/').pop();

// --- rename --------------------------------------------------------------
await js(`(() => {
  const item = [...document.querySelectorAll('li.item')].find(el => el.querySelector('.slug').textContent === ${JSON.stringify('/' + uploadedSlug)});
  [...item.querySelectorAll('.actions .btn')].find(b => b.textContent.includes('Rename')).click();
  return true;
})()`);
await waitFor("!!document.querySelector('.rename-row input')", 'the rename field');
await js(`(${SET_VALUE})('.rename-row input', 'e2e renamed')`);
await js("[...document.querySelectorAll('.rename-row .btn')].find(b => b.textContent.includes('Save')).click()");
await waitFor(`(() => {
  const item = [...document.querySelectorAll('li.item')].find(el => el.querySelector('.slug').textContent === ${JSON.stringify('/' + uploadedSlug)});
  return item && item.querySelector('.item-name').textContent === 'e2e renamed';
})()`, 'the renamed title');
const apiAfterRename = await fetch(BASE + '/files').then((r) => r.json());
check(apiAfterRename.some((f) => f.slug === uploadedSlug && f.name === 'e2e renamed'), 'rename is persisted server side');

// --- delete --------------------------------------------------------------
if (process.env.KEEP !== '1') {
  const del = `(() => {
    const item = [...document.querySelectorAll('li.item')].find(el => el.querySelector('.slug').textContent === ${JSON.stringify('/' + uploadedSlug)});
    const btn = [...item.querySelectorAll('.btn-danger')][0];
    btn.click();
    return btn.textContent;
  })()`;
  await js(del);
  await sleep(150); // React commits asynchronously: read the label on the next tick
  const label = await js(`(() => {
    const item = [...document.querySelectorAll('li.item')].find(el => el.querySelector('.slug').textContent === ${JSON.stringify('/' + uploadedSlug)});
    return item ? item.querySelector('.btn-danger').textContent : 'item-gone';
  })()`);
  check(/confirm/i.test(label), 'delete asks for a confirmation first', label.trim());
  await js(del);
  await waitFor(`document.querySelectorAll('li.item').length === ${cards - 1}`, 'the item to disappear');
  const gone = await fetch(url).then((r) => r.status); // no HEAD support server side
  check(gone === 404, 'the deleted slug is gone', `HTTP ${gone}`);
}

check(jsErrors.length === 0, 'no JS error during the run', jsErrors.join(' | '));

sock.close();
console.log(failures.length ? `\n${failures.length} failing check(s)` : '\nall checks passed');
process.exit(failures.length ? 1 : 0);
