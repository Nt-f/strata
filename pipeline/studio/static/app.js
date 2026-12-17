// Strata Studio UI: hash-routed pages, plain DOM, no framework.
import { createViewer } from './viewer.js';

const $main = document.getElementById('main');
let state = null;          // /api/state
let jobs = [];             // /api/jobs (polled)
let cleanup = [];          // per-page teardown
const jobListeners = new Set();

// ---------------------------------------------------------------- helpers
const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const enc = encodeURIComponent;
const fmtBytes = (n) => n == null ? '' : n >= 1e9 ? (n / 1e9).toFixed(2) + ' GB' : n >= 1e6 ? (n / 1e6).toFixed(1) + ' MB' : n >= 1e3 ? (n / 1e3).toFixed(0) + ' kB' : n + ' B';
const fmtDur = (s) => s == null ? '' : s < 60 ? `${s.toFixed(0)} s` : s < 3600 ? `${Math.floor(s / 60)} min ${Math.floor(s % 60)} s` : `${Math.floor(s / 3600)} h ${Math.floor(s % 3600 / 60)} min`;
const fmtTime = (t) => t ? new Date(t * 1000).toLocaleString() : '';
const cm = (m) => m == null ? '?' : `${(m * 100).toFixed(1)} cm`;

async function api(path, body) {
  const opt = body === undefined ? {} : { method: 'POST', headers: { 'Content-Type': 'application/json', 'X-Studio': '1' }, body: JSON.stringify(body) };
  let r;
  try { r = await fetch(path, opt); } catch (e) { throw new Error('Studio is not responding. Is studio.py still running?'); }
  let d = null;
  try { d = await r.json(); } catch (e) { /* not json */ }
  if (!r.ok) throw new Error((d && d.error) || `HTTP ${r.status}`);
  return d;
}
function toast(msg, bad = false) {
  const t = document.getElementById('toast');
  t.textContent = msg; t.className = bad ? 'bad' : ''; t.hidden = false;
  clearTimeout(toast.tm); toast.tm = setTimeout(() => { t.hidden = true; }, bad ? 9000 : 3500);
}
function errBox(e) { return `<div class="err">${esc(e.message || e)}</div>`; }
function onClick(root, sel, fn) {
  root.querySelectorAll(sel).forEach((el) => el.addEventListener('click', (ev) => { ev.preventDefault(); Promise.resolve(fn(el, ev)).catch((e) => toast(e.message, true)); }));
}
const fileUrl = (p) => '/files/' + p.split('/').map(enc).join('/');
const thumbUrl = (p) => `/api/thumb?path=${enc(p)}`;
function viewHref(path, back) { return `#/view?p=${enc(path)}${back ? '&back=' + enc(back) : ''}`; }
function statusChip(s) { return `<span class="status ${esc(s)}">${esc(s)}</span>`; }
function bar(p, running) {
  const f = p && p.fraction != null ? p.fraction : null;
  return `<div class="bar ${running && f == null ? 'indet' : ''}"><div style="width:${((f ?? 0) * 100).toFixed(1)}%"></div></div>`;
}

// ---------------------------------------------------------------- polling
async function pollJobs() {
  try {
    jobs = await api('/api/jobs');
    const active = jobs.filter((j) => j.status === 'running' || j.status === 'queued').length;
    const b = document.getElementById('jobbadge'); b.hidden = !active; b.textContent = active;
    jobListeners.forEach((f) => f(jobs));
  } catch (e) { /* server down: keep last */ }
}
setInterval(pollJobs, 1500);
function watchJobs(fn) { jobListeners.add(fn); cleanup.push(() => jobListeners.delete(fn)); fn(jobs); }

// ---------------------------------------------------------------- router
const routes = {
  phone: pagePhone, workspace: pageWorkspace, item: pageItem, asset: pageAsset, jobs: pageJobs, job: pageJob,
  settings: pageSettings, view: pageView,
};
async function route() {
  cleanup.forEach((f) => { try { f(); } catch (e) { /* ignore */ } }); cleanup = [];
  const h = location.hash.replace(/^#\/?/, '') || 'workspace';
  const [pathPart, qs] = h.split('?');
  const parts = pathPart.split('/').map(decodeURIComponent);
  const q = Object.fromEntries(new URLSearchParams(qs || ''));
  const name = parts[0];
  document.querySelectorAll('#side a').forEach((a) => a.classList.toggle('on', a.dataset.nav === ({ item: 'workspace', asset: 'workspace', view: 'workspace', job: 'jobs' }[name] || name)));
  $main.className = '';
  $main.innerHTML = '<p class="dim">Loading…</p>';
  try { await (routes[name] || pageWorkspace)(parts.slice(1), q); }
  catch (e) { $main.innerHTML = `<h1>Something went wrong</h1>${errBox(e)}`; }
}
window.addEventListener('hashchange', route);

// ---------------------------------------------------------------- Phone
async function pagePhone() {
  const url = state.settings.phone_url || '';
  $main.innerHTML = `
    <h1>Phone</h1>
    <div class="card">
      <p class="dim small">On the phone open <b>Send to PC</b>. It shows an address like <code>http://192.168.1.20:8642/?k=ABC123</code>. Paste the whole address here (the phone and this PC must be on the same Wi-Fi).</p>
      <div class="row"><input id="purl" class="grow" placeholder="http://PHONE-IP:8642/?k=KEY" value="${esc(url)}"><button class="primary" id="pconnect">List the phone's captures</button></div>
      <div id="plist"></div>
    </div>
    <h2>Transfers</h2><div id="ptransfers"></div>
    <h2>Open from disk</h2>
    <div class="card">${importForm()}</div>`;
  bindImport($main);
  const list = async () => {
    const u = $main.querySelector('#purl').value.trim();
    const el = $main.querySelector('#plist');
    el.innerHTML = '<p class="dim">Asking the phone…</p>';
    try {
      const d = await api(`/api/phone/list?url=${enc(u)}`);
      state.settings.phone_url = u;
      const row = (kind, id, name, bytes) => `<tr><td>${esc(name)}${name !== id ? `<div class="dim small">${esc(id)}</div>` : ''}</td><td>${fmtBytes(bytes)}</td>
        <td><button data-dl="${esc(kind)}" data-id="${esc(id)}" data-bytes="${bytes || 0}">Download</button></td></tr>`;
      el.innerHTML = `<h3>Projects (${d.projects.length})</h3>
        ${d.projects.length ? `<table>${d.projects.map((p) => row('project', p.id, p.name || p.id, p.bytes)).join('')}</table>` : '<p class="dim">No projects on the phone.</p>'}
        <h3>Quick captures (${d.captures.length})</h3>
        ${d.captures.length ? `<table>${d.captures.map((c) => row('capture', c.name, c.name, c.bytes)).join('')}</table>` : '<p class="dim">No quick captures on the phone.</p>'}`;
      onClick(el, '[data-dl]', async (b) => {
        b.disabled = true;
        await api('/api/phone/download', { url: u, kind: b.dataset.dl, id: b.dataset.id, bytes: +b.dataset.bytes });
        toast('Download queued'); pollJobs();
      });
    } catch (e) { el.innerHTML = errBox(e); }
  };
  onClick($main, '#pconnect', list);
  $main.querySelector('#purl').addEventListener('keydown', (e) => { if (e.key === 'Enter') list(); });
  if (url) list();
  watchJobs((js) => {
    const t = js.filter((j) => j.tool === 'download' || j.tool === 'import').slice(0, 8);
    const el = $main.querySelector('#ptransfers'); if (!el) return;
    el.innerHTML = t.length ? `<table>${t.map(jobRow).join('')}</table>` : '<p class="dim">No downloads yet.</p>';
    bindJobRows(el);
  });
}

function importForm() {
  return `<p class="dim small">A capture or project folder, or a zip exported from the phone (older capture-app zips work too). A single <b>.ply / .sog / .glb / .stl / .obj</b> file is linked so you can view it. A folder can be <b>linked</b> (used in place, nothing copied) or <b>copied</b> into the workspace. Zips are unpacked into the workspace.</p>
    <div class="row"><input id="ipath" class="grow" placeholder="/path/to/Capture_20261217_150412.zip or a folder"><button id="ibrowse">Browse…</button></div>
    <div class="row" style="margin-top:8px"><button class="primary" id="ilink">Import (link folder / unpack zip)</button><button id="icopy">Import (copy folder)</button></div>`;
}
function bindImport(root) {
  onClick(root, '#ibrowse', async () => { const p = await browseDialog(root.querySelector('#ipath').value || '~'); if (p) root.querySelector('#ipath').value = p; });
  const go = async (mode) => {
    const p = root.querySelector('#ipath').value.trim();
    if (!p) throw new Error('Type or browse to a folder or zip first');
    await api('/api/import', { path: p, mode });
    toast('Import queued: it shows under Transfers / Jobs'); pollJobs(); setTimeout(() => { if (location.hash.startsWith('#/workspace')) route(); }, 1500);
  };
  onClick(root, '#ilink', () => go('link'));
  onClick(root, '#icopy', () => go('copy'));
}
function browseDialog(start) {
  return new Promise((resolve) => {
    const m = document.createElement('div'); m.className = 'modal';
    m.innerHTML = `<div><div class="row"><b class="grow">Choose a capture folder or zip</b><button data-x>Close</button></div>
      <div class="row" style="margin-top:8px"><button data-up>Up</button><input class="grow" data-path></div><div class="list"></div>
      <div class="row"><span class="dim small grow" data-info></span><button class="primary" data-pick>Use this folder</button></div></div>`;
    document.body.appendChild(m);
    let cur = start;
    const close = (v) => { m.remove(); resolve(v); };
    const load = async (p) => {
      try {
        const d = await api(`/api/browse?path=${enc(p)}`);
        cur = d.path; m.querySelector('[data-path]').value = d.path;
        m.querySelector('[data-info]').textContent = d.here ? `This folder is a ${d.here}` : '';
        const l = m.querySelector('.list');
        l.innerHTML = d.entries.map((e, i) => `<div data-i="${i}">${e.dir ? '📁' : '🗜'} <span class="grow">${esc(e.name)}</span><span class="dim small">${e.capture ? esc(e.capture) : e.dir ? '' : fmtBytes(e.size)}</span></div>`).join('') || '<p class="dim" style="padding:8px">Empty</p>';
        l.querySelectorAll('[data-i]').forEach((el) => {
          const e = d.entries[+el.dataset.i];
          el.addEventListener('dblclick', () => e.dir ? load(d.path + '/' + e.name) : close(d.path + '/' + e.name));
          el.addEventListener('click', () => { l.querySelectorAll('.sel').forEach((x) => x.classList.remove('sel')); el.classList.add('sel'); if (!e.dir) close(d.path + '/' + e.name); else if (e.capture) cur = d.path + '/' + e.name; else load(d.path + '/' + e.name); });
        });
        m.querySelector('[data-up]').onclick = () => load(d.parent);
      } catch (e) { m.querySelector('[data-info]').textContent = e.message; }
    };
    m.querySelector('[data-x]').onclick = () => close(null);
    m.querySelector('[data-pick]').onclick = () => close(cur);
    m.querySelector('[data-path]').addEventListener('keydown', (e) => { if (e.key === 'Enter') load(e.target.value); });
    load(start);
  });
}

// ---------------------------------------------------------------- Workspace
async function pageWorkspace() {
  const items = await api('/api/library');
  const kinds = (k) => Object.entries(k || {}).map(([a, n]) => `${n} ${a}`).join(', ');
  $main.innerHTML = `<h1>Workspace</h1><p class="dim small">${esc(state.workspace)}</p>
    ${items.length ? `<div class="grid">${items.map((i) => `
      <a class="tile" href="#/item/${enc(i.id)}">
        <div class="im" style="${i.thumb ? `background-image:url('${thumbUrl(i.thumb)}')` : ''}">${i.thumb ? '' : 'no preview'}</div>
        <div class="tx"><div class="kind">${esc(i.kind)}${i.linked ? ' · linked' : ''}${i.busy ? ' · <span class="ok">working</span>' : ''}</div>
          <div class="nm">${esc(i.name)}</div><div class="dim small">${esc(kinds(i.kinds))}</div></div>
      </a>`).join('')}</div>` : '<div class="card">The workspace is empty. Download from the <a href="#/phone">Phone</a> or open a folder or zip below.</div>'}
    <h2>Files opened for viewing</h2><div id="loose"></div>
    <h2>Open from disk</h2><div class="card">${importForm()}</div>`;
  bindImport($main);
  const files = await api('/api/files');
  const el = $main.querySelector('#loose');
  el.innerHTML = files.length ? `<table>${files.map((f) => `<tr><td>${esc(f.name)}<div class="dim small">${esc(f.target || 'missing')}</div></td><td class="dim small">${fmtBytes(f.size)}</td>
    <td style="text-align:right">${f.view && !f.missing ? `<a class="btn" href="${viewHref(f.path, '#/workspace')}">View</a> ` : ''}<button data-unlink="${esc(f.name)}">Remove link</button></td></tr>`).join('')}</table>` : '<p class="dim">None. Open a .ply / .sog file below to view a splat made elsewhere.</p>';
  onClick(el, '[data-unlink]', async (b) => { await api('/api/delete', { what: 'file', name: b.dataset.unlink }); route(); });
}

// ---------------------------------------------------------------- Item (project or capture)
const KIND_ORDER = ['room', 'object', 'fixture', 'photos', 'material', 'reference', 'rig', 'capture', 'legacy', '?'];
const KIND_LABEL = { room: 'Rooms', object: 'Objects', fixture: 'Fixtures', photos: 'Photos', material: 'Materials', reference: 'Reference (Pro camera)', rig: 'Rig', capture: 'Capture', legacy: 'Capture (older app)', '?': 'Other' };

async function pageItem([id]) {
  const it = await api(`/api/item?id=${enc(id)}`);
  if (it.kind !== 'project' && it.assets.length === 1) { location.replace(`#/asset/${enc(id)}/_`); return; }
  const groups = {};
  it.assets.forEach((a) => { (groups[a.kind] = groups[a.kind] || []).push(a); });
  const tools = state.tools;
  $main.innerHTML = `
    <div class="row"><a href="#/workspace">Workspace</a><span class="dim">/</span></div>
    <h1>${esc(it.name)} <span class="kind">${esc(it.kind)}</span></h1>
    <div class="card">
      <div class="row">
        <button class="primary" id="kit" ${it.kind !== 'project' ? 'disabled title="Only projects have a room kit"' : ''}>Build room kit (kit.py)</button>
        <button id="blend" ${!tools.blender.ok || !(it.kit || it.kit_pending) ? `disabled title="${esc(!tools.blender.ok ? tools.blender.why : 'Build the room kit first')}"` : ''}>Build Blender scene</button>
        <span class="grow"></span>
        <button class="danger" id="delout">Delete outputs</button><button class="danger" id="delitem">Remove from workspace</button>
      </div>
      <p class="small dim" style="margin:8px 0 0">${!tools.blender.ok ? 'Blender scene: ' + esc(tools.blender.why) + '. ' : ''}${it.kit ? 'Kit built.' : it.kit_pending ? 'Kit job queued.' : 'No kit yet.'} ${it.blend ? 'Blender scene built.' : ''}
      ${it.project && it.project.anchor ? `Anchor (project frame): ${esc(it.project.anchor)}.` : ''}</p>
      <div id="itemjobs"></div>
    </div>
    ${KIND_ORDER.filter((k) => groups[k]).map((k) => `<h2>${esc(KIND_LABEL[k] || k)} (${groups[k].length})</h2><div class="grid">${groups[k].map((a) => assetTile(id, a, it.project && it.project.anchor)).join('')}</div>`).join('')}
    <h2>Project outputs</h2>${outputsTable(it.outputs.filter((o) => !o.name.startsWith('ingest/')), `#/item/${enc(id)}`)}`;
  onClick($main, '#kit', async () => { await api('/api/jobs', { tool: 'kit', item: id }); toast('Room kit queued'); pollJobs(); });
  onClick($main, '#blend', async () => { await api('/api/jobs', { tool: 'blender', item: id, options: { render_check: true } }); toast('Blender build queued'); pollJobs(); });
  bindDelete(id, it.linked);
  watchJobs((js) => itemJobs(js.filter((j) => j.item === id), $main.querySelector('#itemjobs'), () => route()));
}

function assetTile(item, a, anchor) {
  const st = [a.splats.length ? '<span class="ok">splat</span>' : '', a.has_report ? 'solved' : '', a.has_material_fit ? '<span class="ok">fitted</span>' : ''].filter(Boolean).join(' · ');
  return `<a class="tile" href="#/asset/${enc(item)}/${enc(a.id)}">
    <div class="im" style="${a.thumb ? `background-image:url('${thumbUrl(a.thumb)}')` : ''}">${a.thumb ? '' : 'no preview'}</div>
    <div class="tx"><div class="kind">${esc(a.kind)}${a.grade ? ` · grade <span class="grade ${esc(a.grade)}">${esc(a.grade)}</span>` : ''}${a.id === anchor ? ' · anchor' : a.relocalized === false ? ' · <span class="warn">not aligned to room</span>' : ''}</div>
    <div class="nm">${esc(a.name)}</div><div class="dim small">${st || '&nbsp;'}</div></div></a>`;
}

function bindDelete(id, linked) {
  onClick($main, '#delout', async () => {
    if (!confirm('Delete every pipeline output for this item (splats, kit, fits)? The capture itself is kept.')) return;
    await api('/api/delete', { item: id, what: 'outputs' }); toast('Outputs deleted'); route();
  });
  onClick($main, '#delitem', async () => {
    if (!confirm(linked ? 'Remove this linked folder from the workspace? Only the link and the outputs are deleted; your folder stays.' : 'Delete this capture and all its outputs from the workspace?')) return;
    await api('/api/delete', { item: id, what: 'item' }); toast('Removed'); location.hash = '#/workspace';
  });
}

function itemJobs(js, el, onDone) {
  if (!el) return;
  const act = js.filter((j) => j.status === 'running' || j.status === 'queued');
  const prev = el.dataset.active ? el.dataset.active.split(',') : [];
  el.dataset.active = act.map((j) => j.id).join(',');
  if (prev.some((id) => !act.find((j) => j.id === id)) && onDone) { setTimeout(onDone, 300); }
  const recent = js.slice(0, 3);
  el.innerHTML = recent.length ? `<table style="margin-top:10px">${recent.map(jobRow).join('')}</table>` : '';
  bindJobRows(el);
}

function outputsTable(outs, back) {
  if (!outs || !outs.length) return '<p class="dim">No outputs yet.</p>';
  return `<table>${outs.map((o) => `<tr><td>${esc(o.name)}</td><td class="dim small">${fmtBytes(o.size)}</td><td class="dim small">${fmtTime(o.mtime)}</td>
    <td style="text-align:right">${o.view ? `<a class="btn" href="${viewHref(o.path, back)}">View</a> ` : ''}<a class="btn" href="${fileUrl(o.path)}" target="_blank">Open file</a></td></tr>`).join('')}</table>`;
}

// ---------------------------------------------------------------- Asset
const SPLATTABLE = ['room', 'object', 'capture', 'legacy', 'reference', 'rig'];

async function pageAsset([item, asset]) {
  const a = await api(`/api/asset?item=${enc(item)}&asset=${enc(asset)}`);
  const back = `#/asset/${enc(item)}/${enc(asset)}`;
  const isProj = asset !== '_';
  const S = state.stages;
  const stageChips = S.map((s) => `<span class="${a.stages.includes(s) ? 'd' : ''}">${s}</span>`).join('');
  $main.innerHTML = `
    <div class="row"><a href="#/workspace">Workspace</a><span class="dim">/</span>${isProj ? `<a href="#/item/${enc(item)}">${esc(item)}</a><span class="dim">/</span>` : ''}</div>
    <h1>${esc(a.name)} <span class="kind">${esc(a.kind)}</span></h1>
    <div class="row" style="align-items:flex-start;gap:16px">
      ${a.thumb ? `<a href="${viewHref(a.thumb, back)}"><img src="${thumbUrl(a.thumb)}" style="width:260px;border-radius:8px;border:1px solid var(--line)"></a>` : ''}
      <div class="grow">${captureFacts(a)}</div>
    </div>
    <div id="actions"></div>
    <div id="pose"></div>
    <div id="material"></div>
    ${a.splats.length ? `<h2>Splats</h2><div class="row">${a.splats.map((p) => `<a class="btn" href="${viewHref(p, back)}">View ${esc(p.split('/').pop())}</a>`).join('')}</div>` : ''}
    <h2>Pipeline outputs</h2><div class="small" style="margin-bottom:6px"><span class="dim">Ingest stages done:</span> <span class="stages">${stageChips}</span></div>
    ${outputsTable(a.outputs, back)}
    <h2>From the phone</h2>${a.phone_files.length ? outputsTable(a.phone_files.map((f) => ({ ...f, name: f.name })), back) : '<p class="dim">No on-device results in this capture.</p>'}
    ${!isProj ? `<h2>Manage</h2><div class="row"><button class="danger" id="delout">Delete outputs</button><button class="danger" id="delitem">Remove from workspace</button></div>` : ''}`;
  if (!isProj) bindDelete(item, false);
  renderActions(item, asset, a);
  if (a.has_report || a.stages.includes('sfm')) renderPose(item, asset);
  if (a.kind === 'material') renderMaterial(item, asset, back);
}

function captureFacts(a) {
  const c = a.capture || {};
  const rows = [];
  if (c.device) rows.push(['Device', `${c.device} ${c.app ? '· app ' + c.app : ''}`]);
  if (c.started) rows.push(['Recorded', new Date(c.started).toLocaleString()]);
  if (c.duration_s) rows.push(['Length', fmtDur(c.duration_s)]);
  if (c.stream) rows.push(['Video', `${c.stream.w}×${c.stream.h}, ${c.stream.frames ?? '?'} frames, ${c.stream.depth_frames ?? 0} with LiDAR`]);
  if (c.stills) rows.push(['Stills', `${c.stills.count}`]);
  if (c.images) rows.push(['Images', `${c.images} (older capture app: images + ARKit poses + LiDAR points)`]);
  if (a.relocalized != null) rows.push(['Aligned to room', a.relocalized ? 'yes' : '<span class="warn">no (own frame)</span>']);
  if (a.grade) rows.push(['Phone quality grade', `<span class="grade ${esc(a.grade)}">${esc(a.grade)}</span> ${a.issues && a.issues.length ? '<span class="dim small">' + a.issues.map(esc).join('; ') + '</span>' : ''}`]);
  if (a.object) rows.push(['Object', esc(a.object.category || '') + (a.object.box ? ` · box ${a.object.box.size.map((x) => (x * 100).toFixed(0)).join('×')} cm` : '')]);
  if (a.fixture) rows.push(['Fixture', esc(a.fixture.category || '')]);
  if (!rows.length) rows.push(['Folder', esc(a.path)]);
  return `<table class="kv">${rows.map(([k, v]) => `<tr><td>${k}</td><td>${typeof v === 'string' && v.startsWith('<') ? v : v}</td></tr>`).join('')}</table>`;
}

function renderActions(item, asset, a) {
  const el = $main.querySelector('#actions');
  const S = state.stages;
  const t = state.tools;
  let html = '<h2>Process</h2><div class="card">';
  if (SPLATTABLE.includes(a.kind)) {
    const warn = [];
    if (!t.python.ok) warn.push(t.python.why);
    if (!t.lichtfeld.ok) warn.push(t.lichtfeld.why);
    if (!t.splat_transform.ok) warn.push(t.splat_transform.why);
    html += `<div class="row">
        <button class="primary" data-ingest="full">Make splat (full ingest)</button>
        <button data-ingest="solve">Solve cameras only (no training)</button>
        <button data-ingest="select">Pick frames only</button>
      </div>
      ${warn.length ? `<p class="warn small">${warn.map(esc).join('<br>')}</p>` : ''}
      <details style="margin-top:10px"><summary>Options</summary>
        <div class="row" style="margin-top:8px;align-items:flex-end">
          <label class="f">Redo from stage<select data-o="from"><option value="">(use cache)</option>${S.map((s) => `<option>${s}</option>`).join('')}</select></label>
          <label class="f">Stop after stage<select data-o="until">${S.filter((s) => s !== 'extract').map((s) => `<option ${s === 'export' ? 'selected' : ''}>${s}</option>`).join('')}</select></label>
          <label class="f">Camera poses<select data-o="poses"><option value="sfm">re-solve (COLMAP)</option><option value="arkit">trust ARKit</option></select></label>
          <label class="f">Max frames<input data-o="max_frames" type="number" placeholder="400" style="width:90px"></label>
          <label class="f">Training iterations<input data-o="iters" type="number" placeholder="30000" style="width:110px"></label>
          <label class="f">Max splats<input data-o="max_cap" type="number" placeholder="3000000" style="width:110px"></label>
          <label class="f grow">Extra ingest.py arguments<input data-o="extra" placeholder="--voxel 0.01"></label>
        </div>
        <div class="row" style="margin-top:8px"><button data-ingest="custom">Run ingest with these options</button></div>
      </details>`;
  } else if (a.kind === 'material') {
    html += `<div class="row"><button class="primary" data-material>Fit material on the PC (material.py)</button></div>
      <details style="margin-top:10px"><summary>Options</summary><div class="row" style="margin-top:8px;align-items:flex-end">
        <label class="f">Texel size (mm)<input data-o="texel_mm" type="number" step="0.1" placeholder="0.5" style="width:90px"></label>
        <label class="f">Tile crop fraction<input data-o="crop" type="number" step="0.05" placeholder="0.8" style="width:90px"></label>
        <label class="c"><input type="checkbox" data-o="free_f0"> metal (fit F0)</label>
        <label class="c"><input type="checkbox" data-o="no_align"> trust poses (skip alignment)</label>
        <label class="f grow">Extra arguments<input data-o="extra"></label></div></details>`;
  } else {
    html += `<p class="dim">${esc(a.kind)} assets are posed stills: the room kit uses them directly. Build the kit from the project page.</p>`;
  }
  html += '<div id="assetjobs"></div></div>';
  el.innerHTML = html;
  const opts = () => {
    const o = {};
    el.querySelectorAll('[data-o]').forEach((i) => { const v = i.type === 'checkbox' ? i.checked : i.value.trim(); if (v !== '' && v !== false) o[i.dataset.o] = v; });
    return o;
  };
  onClick(el, '[data-ingest]', async (b) => {
    const mode = b.dataset.ingest;
    let o = mode === 'custom' ? opts() : mode === 'select' ? { until: 'select' } : mode === 'solve' ? { until: 'fuse' } : {};
    if (mode === 'custom' && o.until === 'export') delete o.until;
    await api('/api/jobs', { tool: 'ingest', item, asset, options: o });
    toast('Ingest queued'); pollJobs();
  });
  onClick(el, '[data-material]', async () => {
    await api('/api/jobs', { tool: 'material', item, asset, options: opts() }); toast('Material fit queued'); pollJobs();
  });
  watchJobs((js) => itemJobs(js.filter((j) => j.item === item && (j.asset || '_') === asset), el.querySelector('#assetjobs'), () => route()));
}

// ---------------------------------------------------------------- Pose correction
async function renderPose(item, asset) {
  const el = $main.querySelector('#pose');
  let d;
  try { d = await api(`/api/pose?item=${enc(item)}&asset=${enc(asset)}`); } catch (e) { el.innerHTML = errBox(e); return; }
  const r = d.report || {};
  const sfm = r.sfm || {};
  let html = '<h2>Pose correction</h2><div class="card">';
  if (sfm.arkit_drift_m) {
    const dm = sfm.arkit_drift_m, dd = sfm.arkit_drift_deg || {};
    html += `<div class="big">Camera positions corrected: the phone's ARKit poses were off by ${cm(dm.median)} (typical), ${cm(dm.p90)} at worst for 9 in 10 frames.</div>
      <p>The PC re-solved every camera with COLMAP and fitted the result back onto ARKit's scale and gravity, so those errors are removed from the splat.
      ${dd.median != null ? `Camera angles were off by ${dd.median.toFixed(2)}° (typical), ${dd.p90.toFixed(2)}° (p90).` : ''}</p>
      <table class="kv">
        <tr><td>Frames registered</td><td>${sfm.registered} of ${sfm.total} (${(100 * sfm.registered / Math.max(1, sfm.total)).toFixed(0)} %)</td></tr>
        <tr><td>Frames rejected as wrong matches</td><td>${sfm.rejected ?? 0}</td></tr>
        <tr><td>Largest ARKit error</td><td>${cm(dm.max)}</td></tr>
        <tr><td>Scale of the solve</td><td>${sfm.scale != null ? sfm.scale.toFixed(4) : '?'}</td></tr>
        ${r.points_sfm != null ? `<tr><td>Points</td><td>${r.points_sfm.toLocaleString()} from the camera solve + ${(r.points_lidar || 0).toLocaleString()} from LiDAR</td></tr>` : ''}
      </table>
      <p class="dim small">The error after correction is not measured by ingest (there is no ground truth on a real capture); report.json only records how far ARKit was from the solve.</p>`;
  } else if (sfm.poses === 'arkit') {
    html += `<p>Camera poses were taken from ARKit as-is (no re-solve${sfm.registered != null ? '' : ', or the solve failed and ingest fell back to ARKit'}). No correction was applied.</p>`;
  } else if (sfm.poses === 'sfm-unposed') {
    html += `<p>Unposed capture: cameras were solved from scratch (${sfm.registered} of ${sfm.total} registered), turned upright with ${esc(sfm.up || 'gravity')} and scaled by LiDAR. There were no ARKit poses to correct.</p>`;
  } else {
    html += `<p class="dim">No pose report yet.</p>`;
  }
  const fr = (d.frames || []).filter((f) => f.err_m != null);
  if (fr.length) html += `<h3>Per-frame correction (distance between ARKit's and the re-solved camera position)</h3>${plot(fr, sfm.arkit_drift_m)}`;
  if (r.quality && r.quality.grade) html += `<p class="small">Phone quality grade from the stream: <span class="grade ${esc(r.quality.grade)}">${esc(r.quality.grade)}</span></p>`;
  if (d.notes.length) html += `<p class="dim small">${d.notes.map(esc).join('<br>')}</p>`;
  el.innerHTML = html + '</div>';
}

function plot(fr, dm) {
  const W = 900, H = 240, L = 48, R = 10, T = 12, B = 28;
  const ys = fr.map((f) => f.err_m * 100);
  const ymax = Math.max(1, ...ys) * 1.08;
  const x = (i) => L + (W - L - R) * (fr.length === 1 ? 0.5 : i / (fr.length - 1));
  const y = (v) => T + (H - T - B) * (1 - v / ymax);
  const step = ymax > 40 ? 10 : ymax > 15 ? 5 : ymax > 6 ? 2 : 1;
  let g = '';
  for (let v = 0; v <= ymax; v += step) g += `<line x1="${L}" x2="${W - R}" y1="${y(v)}" y2="${y(v)}" stroke="#2a2e34"/><text x="${L - 6}" y="${y(v) + 4}" fill="#9aa1a9" font-size="11" text-anchor="end">${v}</text>`;
  const pts = fr.map((f, i) => `${x(i).toFixed(1)},${y(f.err_m * 100).toFixed(1)}`).join(' ');
  const med = dm && dm.median != null ? `<line x1="${L}" x2="${W - R}" y1="${y(dm.median * 100)}" y2="${y(dm.median * 100)}" stroke="#d29922" stroke-dasharray="4 4"/><text x="${W - R}" y="${y(dm.median * 100) - 4}" fill="#d29922" font-size="11" text-anchor="end">median ${cm(dm.median)}</text>` : '';
  const dots = fr.map((f, i) => `<circle cx="${x(i).toFixed(1)}" cy="${y(f.err_m * 100).toFixed(1)}" r="2" fill="#4c9aff"><title>${esc(f.name)}: ${cm(f.err_m)}</title></circle>`).join('');
  return `<svg class="plot" viewBox="0 0 ${W} ${H}" preserveAspectRatio="none">${g}<polyline points="${pts}" fill="none" stroke="#4c9aff" stroke-width="1.2" opacity=".6"/>${dots}${med}
    <text x="${L}" y="${H - 8}" fill="#9aa1a9" font-size="11">frame 1</text><text x="${W - R}" y="${H - 8}" fill="#9aa1a9" font-size="11" text-anchor="end">frame ${fr.length} (in capture order) · cm</text></svg>`;
}

// ---------------------------------------------------------------- Material
async function renderMaterial(item, asset, back) {
  const el = $main.querySelector('#material');
  let d;
  try { d = await api(`/api/material?item=${enc(item)}&asset=${enc(asset)}`); } catch (e) { el.innerHTML = errBox(e); return; }
  const maps = (list) => `<div class="maps">${list.map((m) => `<figure onclick="location.hash='${viewHref(m.path, back)}'"><img src="${fileUrl(m.path)}" loading="lazy"><figcaption>${esc(m.name)}</figcaption></figure>`).join('')}</div>`;
  const kv = (o) => `<table class="kv">${Object.entries(o).map(([k, v]) => `<tr><td>${esc(k)}</td><td>${esc(typeof v === 'object' ? JSON.stringify(v) : v)}</td></tr>`).join('')}</table>`;
  let html = '<h2>Material</h2>';
  const mj = d.material_json || {};
  html += `<div class="card"><div class="row"><b>${esc(mj.label || d.name)}</b><span class="dim">${mj.applies_to ? 'for ' + esc(mj.applies_to) : ''}</span></div>
    <p class="small dim">${mj.plane && mj.plane.size ? `Sample square ${mj.plane.size.map((s) => (s * 100).toFixed(0)).join(' × ')} cm · ` : ''}${mj.grain_axis ? 'grain ' + esc(mj.grain_axis) + ' · ' : ''}torch ${mj.torch_enabled || (mj.torch && mj.torch.enabled) ? 'on' : 'off'}${mj.angle_bins_total ? ` · ${mj.angle_bins_covered ?? 0} of ${mj.angle_bins_total} angles covered` : ''}</p></div>`;
  const look = d.look_json;
  if (look) {
    const known = [];
    const tile = look.tileCm;                       // phone MaterialLook: source, rotation, tileCm, light, shine, bumps
    if (tile != null) known.push(['Tile size', `${Array.isArray(tile) ? tile.join(' × ') : (+tile).toFixed(1)} cm`]);
    const rot = look.rotation;
    if (rot != null) known.push(['Rotation', `${rot}°`]);
    const src = look.source;
    if (look.shine != null) known.push(['Shine (roughness map)', look.shine ? 'on' : 'off']);
    if (look.bumps != null) known.push(['Bumps (normal map)', look.bumps ? 'on' : 'off']);
    if (look.light != null) known.push(['Preview light', `${(+look.light).toFixed(2)}×`]);
    if (src != null) known.push(['Texture source', typeof src === 'object' ? JSON.stringify(src) : String(src)]);
    html += `<h3>Phone look (ondevice/material/look.json)</h3><div class="card">${known.length ? `<table class="kv">${known.map(([k, v]) => `<tr><td>${k}</td><td>${esc(v)}</td></tr>`).join('')}</table><details><summary>All fields</summary>${kv(look)}</details>` : kv(look)}</div>`;
  }
  html += `<h3>PC fit (material.py)</h3>`;
  if (d.pc_maps.length) {
    const pj = d.pc_json || {};
    const sz = pj.size_m != null ? (Array.isArray(pj.size_m) ? pj.size_m.map((s) => (s * 100).toFixed(1)).join(' × ') : (pj.size_m * 100).toFixed(1)) + ' cm tile' : '';
    html += `<p class="small">${esc(sz)}${pj.mode ? ` · mode ${esc(pj.mode)}` : ''}</p>${maps(d.pc_maps)}${pj && Object.keys(pj).length ? `<details style="margin-top:8px"><summary>material_out.json</summary>${kv(pj)}</details>` : ''}`;
  } else html += '<p class="dim">Not fitted on the PC yet. Use "Fit material on the PC" above.</p>';
  html += `<h3>Phone preview (ondevice/material)</h3>`;
  html += d.phone_maps.length ? maps(d.phone_maps) + (d.preview_json ? `<details style="margin-top:8px"><summary>preview.json</summary>${kv(d.preview_json)}</details>` : '') : '<p class="dim">The phone did not make a preview for this sample.</p>';
  el.innerHTML = html;
}

// ---------------------------------------------------------------- Jobs
function jobRow(j) {
  const run = j.status === 'running';
  const p = j.progress || {};
  return `<tr><td>${statusChip(j.status)}</td><td><a href="#/job/${enc(j.id)}">${esc(j.title)}</a>
      ${j.error ? `<div class="small" style="color:var(--bad)">${esc(j.error)}</div>` : ''}${run && p.text ? `<div class="dim small">${esc(p.text)}</div>` : ''}</td>
    <td style="width:160px">${run || j.status === 'queued' ? bar(p, run) : ''}</td>
    <td class="dim small">${j.elapsed != null ? fmtDur(j.elapsed) : fmtTime(j.created)}</td>
    <td style="text-align:right;white-space:nowrap">${j.item && j.status === 'done' && (j.tool === 'download' || j.tool === 'import') ? `<a class="btn" href="#/item/${enc(j.item)}">Open</a> ` : ''}<a class="btn" href="#/job/${enc(j.id)}">Log</a>
      ${run || j.status === 'queued' ? `<button data-cancel="${esc(j.id)}">Cancel</button>` : ''}</td></tr>`;
}
function bindJobRows(el) {
  onClick(el, '[data-cancel]', async (b) => { b.disabled = true; await api(`/api/jobs/${enc(b.dataset.cancel)}/cancel`, {}); toast('Cancelling…'); pollJobs(); });
}
async function pageJobs() {
  $main.innerHTML = `<div class="row"><h1 class="grow">Jobs</h1><button id="clear">Clear finished</button></div>
    <p class="dim small">Pipeline jobs run one at a time, in order. Downloads and imports run alongside them.</p><div id="jl"></div>`;
  onClick($main, '#clear', async () => { await api('/api/jobs/clear', {}); pollJobs(); });
  watchJobs((js) => {
    const el = $main.querySelector('#jl'); if (!el) return;
    el.innerHTML = js.length ? `<table>${js.map(jobRow).join('')}</table>` : '<p class="dim">No jobs yet. Start one from a capture or project page.</p>';
    bindJobRows(el);
  });
}
async function pageJob([id]) {
  $main.innerHTML = `<div class="row"><a href="#/jobs">Jobs</a><span class="dim">/</span></div><div id="jh"></div>
    <div class="row" style="margin:8px 0"><label class="c"><input type="checkbox" id="follow" checked> follow the end</label></div><pre class="log" id="log"></pre>`;
  const logEl = $main.querySelector('#log');
  let off = 0, alive = true, last = '';
  cleanup.push(() => { alive = false; });
  const tick = async () => {
    if (!alive) return;
    try {
      const d = await api(`/api/jobs/${enc(id)}?offset=${off}`);
      off = d.offset;
      if (d.text) { logEl.append(document.createTextNode(d.text)); if ($main.querySelector('#follow').checked) logEl.scrollTop = logEl.scrollHeight; }
      const j = d.job; const p = j.progress || {};
      const key = JSON.stringify([j.status, p, j.error, Math.floor(j.elapsed || 0)]);
      if (key !== last) {
        last = key;
        const st = p.stages ? `<div class="stages" style="margin:6px 0">${p.stages.map((s) => `<span class="${(p.done || []).includes(s) ? 'd' : s === p.stage && j.status === 'running' ? 'c' : ''}">${s}</span>`).join('')}</div>` : '';
        const back = j.item ? (j.asset && j.asset !== '_' ? `#/asset/${enc(j.item)}/${enc(j.asset)}` : `#/item/${enc(j.item)}`) : '';
        $main.querySelector('#jh').innerHTML = `<div class="row"><h1 class="grow">${esc(j.title)}</h1>${statusChip(j.status)}
            ${j.status === 'running' || j.status === 'queued' ? '<button id="jcancel">Cancel</button>' : ''}${back ? `<a class="btn" href="${back}">Go to ${j.tool === 'download' || j.tool === 'import' ? 'item' : 'results'}</a>` : ''}</div>
          ${j.error ? errBox(j.error) : ''}${st}${j.status === 'running' ? bar(p, true) : ''}
          <p class="dim small">${j.status === 'running' && p.text ? esc(p.text) + ' · ' : ''}${j.started ? 'started ' + fmtTime(j.started) : 'queued ' + fmtTime(j.created)}${j.elapsed != null ? ' · ' + fmtDur(j.elapsed) : ''}${j.out ? ' · output ' + esc(j.out) : ''}</p>`;
        onClick($main, '#jcancel', async () => { await api(`/api/jobs/${enc(id)}/cancel`, {}); toast('Cancelling…'); });
      }
      if (j.status === 'running' || j.status === 'queued' || d.text.length >= 1 << 20) setTimeout(tick, d.text.length >= 1 << 20 ? 50 : 1000);
    } catch (e) { $main.querySelector('#jh').innerHTML = errBox(e); }
  };
  tick();
}

// ---------------------------------------------------------------- Settings
async function pageSettings() {
  state = await api('/api/state');
  const F = [['python', 'Python for the pipeline (needs pycolmap, numpy, opencv)'], ['lichtfeld', 'LichtFeld-Studio trainer (LICHTFELD)'],
    ['splat_transform', 'splat-transform (SPLAT_TRANSFORM)'], ['blender', 'Blender (for the room scene)'], ['ssl_cert_file', 'SSL_CERT_FILE (for COLMAP vocab-tree download)']];
  $main.innerHTML = `<h1>Settings</h1><div class="card">
    ${F.map(([k, label]) => `<label class="f" style="margin-bottom:10px">${label}<input class="wide" data-k="${k}" value="${esc(state.settings[k])}">
      ${state.tools[k] ? `<span class="small ${state.tools[k].ok ? 'ok' : 'warn'}">${state.tools[k].ok ? 'found' : esc(state.tools[k].why)}</span>` : ''}</label>`).join('')}
    <div class="row"><button class="primary" id="save">Save</button><button id="detect">Fill in detected defaults</button></div></div>
    <p class="dim small">Workspace: ${esc(state.workspace)} · pipeline: ${esc(state.pipeline)}</p>`;
  onClick($main, '#save', async () => {
    const b = {}; $main.querySelectorAll('[data-k]').forEach((i) => { b[i.dataset.k] = i.value; });
    await api('/api/settings', b); toast('Saved'); pageSettings();
  });
  onClick($main, '#detect', () => { $main.querySelectorAll('[data-k]').forEach((i) => { i.value = state.defaults[i.dataset.k] ?? i.value; }); });
}

// ---------------------------------------------------------------- Viewer
async function pageView(_, q) {
  const p = q.p || '';
  const name = p.split('/').pop();
  const ext = (name.split('.').pop() || '').toLowerCase();
  const backLink = q.back ? `<a class="btn" href="${esc(q.back)}">Back</a>` : '<a class="btn" href="javascript:history.back()">Back</a>';
  $main.className = 'full';
  if (['png', 'jpg', 'jpeg', 'webp'].includes(ext)) {
    $main.innerHTML = `<div class="viewer-bar">${backLink}<b>${esc(name)}</b><span class="grow"></span><button id="actual">Actual size</button><a class="btn" href="${fileUrl(p)}" target="_blank">Open file</a></div>
      <div class="imgview" id="iv"><img src="${fileUrl(p)}"></div>`;
    onClick($main, '#actual', (b) => { const iv = $main.querySelector('#iv'); iv.classList.toggle('actual'); b.classList.toggle('on'); });
    return;
  }
  let kind = ['sog', 'splat'].includes(ext) ? 'splat' : 'mesh';
  let info = null;
  if (ext === 'ply') { info = await api(`/api/plyinfo?path=${enc(p)}`); kind = info.kind === 'splat' ? 'splat' : 'mesh'; }
  const yDown = /(^|\/)(final|train)\//.test(p) && kind === 'splat';
  const zUp = ext === 'stl' || /scan_mm|\/model\./.test(p);
  const up = q.up || (yDown ? 'y-down' : zUp ? 'z' : 'y');
  $main.innerHTML = `<div class="viewer-bar">${backLink}<b>${esc(name)}</b><span class="dim small" id="vinfo"></span><span class="grow"></span>
      <button id="orbit" class="on" title="Drag to turn around the model; up stays up">Orbit</button><button id="fly" title="WASD to move, Q/E down/up, drag to look">Fly</button>
      <button id="reset">Reset view</button>
      <label class="c small">Up axis <select id="up"><option value="y">+Y (phone / ARKit)</option><option value="y-down">−Y (COLMAP / trained splat)</option><option value="z">+Z (CAD / Blender)</option></select></label>
      <a class="btn" href="${fileUrl(p)}" target="_blank">Download</a></div>
    <div class="viewer-wrap" id="vw"><div class="viewer-msg" id="vmsg">Loading ${esc(name)}…</div>
      <div class="viewer-help">Orbit: drag to turn · right-drag or Shift-drag to pan · wheel to zoom · R reset · F fly&nbsp;&nbsp;|&nbsp;&nbsp;Fly: WASD move · Q/E down/up · Shift faster · wheel speed · double-click to orbit here</div></div>`;
  $main.querySelector('#up').value = up;
  const msg = $main.querySelector('#vmsg');
  if (info && kind === 'splat' && info.size > 1.5e9 && !q.big) {
    msg.innerHTML = `This splat is ${fmtBytes(info.size)}: loading it can take a minute and several GB of memory. A .sog of the same splat is much smaller.<br><br>
      <a class="btn" href="${location.hash}&big=1">Load the .ply anyway</a>`;
    return;
  }
  let v;
  try {
    v = createViewer($main.querySelector('#vw'), {
      onInfo: (i) => { if (i.mode) { $main.querySelector('#orbit').classList.toggle('on', i.mode === 'orbit'); $main.querySelector('#fly').classList.toggle('on', i.mode === 'fly'); } },
    });
  } catch (e) { msg.innerHTML = `Could not start 3D graphics (WebGL 2): ${esc(e.message)}`; return; }
  cleanup.push(() => v.destroy());
  window.__viewer = v;
  const t0 = performance.now();
  try {
    const r = await v.load(fileUrl(p), { kind, name, up });
    msg.remove();
    const what = r.type === 'splat' ? `${(r.count || 0).toLocaleString()} splats` : r.vertices ? `${r.vertices.toLocaleString()} vertices${r.triangles ? ', ' + r.triangles.toLocaleString() + ' triangles' : ''}` : '';
    $main.querySelector('#vinfo').textContent = `${what} · loaded in ${((performance.now() - t0) / 1000).toFixed(1)} s`;
    document.body.dataset.viewerReady = '1';
  } catch (e) {
    msg.innerHTML = `Could not load ${esc(name)}: ${esc(e.message)}`;
    document.body.dataset.viewerReady = 'error';
  }
  onClick($main, '#orbit', () => v.setMode('orbit'));
  onClick($main, '#fly', () => v.setMode('fly'));
  onClick($main, '#reset', () => v.reset());
  $main.querySelector('#up').addEventListener('change', (e) => v.setUp(e.target.value));
}

// ---------------------------------------------------------------- boot
(async () => {
  try { state = await api('/api/state'); } catch (e) { $main.innerHTML = errBox(e); return; }
  document.getElementById('wsfoot').textContent = state.workspace;
  await pollJobs();
  route();
})();
