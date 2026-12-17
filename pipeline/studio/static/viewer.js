// 3D viewer: Gaussian splats (PlayCanvas GSplat: .ply / .sog) and meshes (.ply / .stl / .obj / .glb).
// Camera: turntable orbit (world up stays up, no roll) or fly (WASD + mouse look).
import * as pc from './vendor/playcanvas.min.mjs';

const UP = { 'y': [0, 0, 0], 'y-down': [180, 0, 0], 'z': [-90, 0, 0] };

export function createViewer(wrap, { onInfo, onError } = {}) {
  const canvas = document.createElement('canvas');
  canvas.tabIndex = 0;
  wrap.appendChild(canvas);
  const app = new pc.Application(canvas, {
    mouse: null, keyboard: null,
    graphicsDeviceOptions: { antialias: false, deviceTypes: ['webgl2'], powerPreference: 'high-performance' },
  });
  app.graphicsDevice.maxPixelRatio = Math.min(window.devicePixelRatio || 1, 2);
  app.setCanvasFillMode(pc.FILLMODE_NONE);
  app.setCanvasResolution(pc.RESOLUTION_AUTO);
  const fit = () => { const r = wrap.getBoundingClientRect(); app.resizeCanvas(Math.max(1, r.width), Math.max(1, r.height)); };
  const ro = new ResizeObserver(fit); ro.observe(wrap); fit();

  app.scene.ambientLight = new pc.Color(0.45, 0.45, 0.48);
  const cam = new pc.Entity('camera');
  cam.addComponent('camera', { clearColor: new pc.Color(0.07, 0.075, 0.085), fov: 60, nearClip: 0.01, farClip: 1000 });
  app.root.addChild(cam);
  const light = new pc.Entity('light');
  light.addComponent('light', { type: 'directional', intensity: 0.9 });
  light.setEulerAngles(50, 30, 0);
  app.root.addChild(light);
  const root = new pc.Entity('model');
  app.root.addChild(root);
  app.start();

  // ---- camera state
  const st = { mode: 'orbit', yaw: 35, pitch: -20, dist: 5, target: new pc.Vec3(), pos: new pc.Vec3(), radius: 1, center: new pc.Vec3(), keys: {}, speed: 1 };
  let home = null;
  const place = () => {
    if (st.mode === 'orbit') {
      cam.setPosition(st.target);
      cam.setEulerAngles(st.pitch, st.yaw, 0);
      cam.translateLocal(0, 0, st.dist);
      st.pos.copy(cam.getPosition());
    } else {
      cam.setPosition(st.pos);
      cam.setEulerAngles(st.pitch, st.yaw, 0);
    }
  };
  const setClip = () => {
    cam.camera.nearClip = Math.max(st.radius * 0.0005, 1e-4);
    cam.camera.farClip = st.radius * 200;
  };
  const reset = () => {
    if (!home) return;
    st.mode === 'fly' && (st.mode = 'orbit');
    st.target.copy(home.center); st.yaw = 35; st.pitch = -25; st.dist = home.radius * 1.9;
    place();
  };
  app.on('update', (dt) => {
    if (st.mode !== 'fly') return;
    const k = st.keys; const v = new pc.Vec3();
    const f = cam.forward, r = cam.right;
    if (k.KeyW || k.ArrowUp) v.add(f);
    if (k.KeyS || k.ArrowDown) v.sub(f);
    if (k.KeyD || k.ArrowRight) v.add(r);
    if (k.KeyA || k.ArrowLeft) v.sub(r);
    if (k.KeyE || k.Space) v.y += 1;
    if (k.KeyQ || k.KeyC) v.y -= 1;
    if (v.lengthSq() > 0) {
      v.normalize().mulScalar(st.radius * 0.35 * st.speed * (k.ShiftLeft || k.ShiftRight ? 3 : 1) * dt);
      st.pos.add(v); place();
    }
  });

  // ---- input
  let drag = null;
  canvas.addEventListener('contextmenu', (e) => e.preventDefault());
  canvas.addEventListener('pointerdown', (e) => {
    canvas.focus();
    canvas.setPointerCapture(e.pointerId);
    drag = { x: e.clientX, y: e.clientY, pan: e.button === 2 || e.button === 1 || e.shiftKey };
  });
  canvas.addEventListener('pointerup', () => { drag = null; });
  canvas.addEventListener('pointermove', (e) => {
    if (!drag) return;
    const dx = e.clientX - drag.x, dy = e.clientY - drag.y;
    drag.x = e.clientX; drag.y = e.clientY;
    if (drag.pan) {
      const h = canvas.clientHeight || 1;
      const d = st.mode === 'orbit' ? st.dist : st.radius * 0.5;
      const k = 2 * d * Math.tan(cam.camera.fov * Math.PI / 360) / h;
      const off = new pc.Vec3().add(cam.right.clone().mulScalar(-dx * k)).add(cam.up.clone().mulScalar(dy * k));
      if (st.mode === 'orbit') st.target.add(off); else st.pos.add(off);
    } else {
      st.yaw -= dx * 0.3;
      st.pitch = Math.max(-89, Math.min(89, st.pitch - dy * 0.3));
    }
    place();
  });
  canvas.addEventListener('wheel', (e) => {
    e.preventDefault();
    const s = Math.exp(Math.sign(e.deltaY) * Math.min(Math.abs(e.deltaY), 120) * 0.0015);
    if (st.mode === 'orbit') { st.dist = Math.max(st.radius * 0.002, st.dist * s); place(); }
    else { st.speed = Math.max(0.05, Math.min(20, st.speed / s)); onInfo && onInfo({ speed: st.speed }); }
  }, { passive: false });
  canvas.addEventListener('dblclick', () => {   // orbit around the point in front of the camera at the current distance
    if (st.mode === 'orbit') return;
    st.target.copy(st.pos).add(cam.forward.clone().mulScalar(st.radius * 0.5)); st.dist = st.radius * 0.5; st.mode = 'orbit'; place();
    onInfo && onInfo({ mode: 'orbit' });
  });
  const kd = (e) => { if (document.activeElement !== canvas) return; st.keys[e.code] = true; if (e.code === 'KeyR') reset(); if (e.code === 'KeyF') setMode(st.mode === 'fly' ? 'orbit' : 'fly'); if (e.code.startsWith('Arrow') || e.code === 'Space') e.preventDefault(); };
  const ku = (e) => { st.keys[e.code] = false; };
  window.addEventListener('keydown', kd); window.addEventListener('keyup', ku);
  window.addEventListener('blur', () => { st.keys = {}; });

  function setMode(m) {
    if (m === st.mode) return;
    if (m === 'fly') { st.pos.copy(cam.getPosition()); }
    else { st.target.copy(cam.getPosition()).add(cam.forward.clone().mulScalar(st.dist)); }
    st.mode = m; place(); canvas.focus();
    onInfo && onInfo({ mode: m });
  }

  function frame(localMin, localMax) {
    // world AABB of the model's local box under the current up-axis rotation
    const m = root.getWorldTransform();
    const mn = new pc.Vec3(Infinity, Infinity, Infinity), mx = new pc.Vec3(-Infinity, -Infinity, -Infinity);
    for (let i = 0; i < 8; i++) {
      const p = new pc.Vec3(i & 1 ? localMax[0] : localMin[0], i & 2 ? localMax[1] : localMin[1], i & 4 ? localMax[2] : localMin[2]);
      m.transformPoint(p, p); mn.min(p); mx.max(p);
    }
    const center = new pc.Vec3().add2(mn, mx).mulScalar(0.5);
    const radius = Math.max(1e-3, new pc.Vec3().sub2(mx, mn).length() * 0.5);
    home = { center, radius, localMin, localMax };
    st.radius = radius; setClip(); reset();
  }

  let bounds = null;
  function setUp(axis) {
    const e = UP[axis] || UP.y;
    root.setEulerAngles(e[0], e[1], e[2]);
    if (bounds) frame(bounds[0], bounds[1]);
  }

  // ---- loaders
  function robustBounds(c) {
    // 2nd-98th percentile per axis of the splat centres, grown by 15 %: stray floaters don't decide the frame
    const n = c.length / 3; const step = Math.max(1, Math.floor(n / 200000));
    const ax = [[], [], []];
    for (let i = 0; i < n; i += step) for (let a = 0; a < 3; a++) { const v = c[i * 3 + a]; if (Number.isFinite(v)) ax[a].push(v); }
    const lo = [], hi = [];
    for (let a = 0; a < 3; a++) {
      const s = Float32Array.from(ax[a]).sort();
      const l = s[Math.floor(s.length * 0.02)], h = s[Math.floor(s.length * 0.98)], g = (h - l) * 0.15;
      lo.push(l - g); hi.push(h + g);
    }
    return [lo, hi];
  }

  function loadSplat(url, name) {
    return new Promise((resolve, reject) => {
      const asset = new pc.Asset(name, 'gsplat', { url });
      asset.on('load', () => {
        const ent = new pc.Entity('splat');
        ent.addComponent('gsplat', { asset });
        root.addChild(ent);
        const res = asset.resource;
        let b = null;
        try { if (res.centers && res.centers.length) b = robustBounds(res.centers); } catch (e) { /* fall back to the aabb */ }
        if (!b) { const a = res.aabb; const mn = a.getMin(), mx = a.getMax(); b = [[mn.x, mn.y, mn.z], [mx.x, mx.y, mx.z]]; }
        bounds = b; frame(b[0], b[1]);
        resolve({ type: 'splat', count: res.numSplats });
      });
      asset.on('error', (err) => reject(new Error(String(err))));
      app.assets.add(asset); app.assets.load(asset);
    });
  }

  function addMesh(g) {
    const { pos, idx, col, points } = g;
    const mesh = new pc.Mesh(app.graphicsDevice);
    mesh.setPositions(pos);
    if (!points) mesh.setNormals(g.nrm && g.nrm.length === pos.length ? g.nrm : pc.calculateNormals(pos, idx));
    if (col) mesh.setColors32(col);
    if (idx && !points) mesh.setIndices(idx.length && pos.length / 3 > 65535 ? Uint32Array.from(idx) : idx);
    mesh.update(points ? pc.PRIMITIVE_POINTS : pc.PRIMITIVE_TRIANGLES);
    const mat = new pc.StandardMaterial();
    mat.diffuse = new pc.Color(0.78, 0.78, 0.8);
    if (col) { mat.diffuseVertexColor = true; mat.diffuse = new pc.Color(1, 1, 1); }
    if (points) { mat.useLighting = false; mat.emissive = new pc.Color(1, 1, 1); if (col) { mat.emissiveVertexColor = true; } }
    mat.cull = pc.CULLFACE_NONE;
    mat.update();
    const ent = new pc.Entity('mesh');
    ent.addComponent('render', { meshInstances: [new pc.MeshInstance(mesh, mat)] });
    root.addChild(ent);
    const mn = [Infinity, Infinity, Infinity], mx = [-Infinity, -Infinity, -Infinity];
    for (let i = 0; i < pos.length; i += 3) for (let a = 0; a < 3; a++) { const v = pos[i + a]; if (v < mn[a]) mn[a] = v; if (v > mx[a]) mx[a] = v; }
    bounds = [mn, mx]; frame(mn, mx);
    return { type: points ? 'points' : 'mesh', vertices: pos.length / 3, triangles: idx ? idx.length / 3 : 0 };
  }

  async function loadGlb(url, name) {
    return new Promise((resolve, reject) => {
      const asset = new pc.Asset(name, 'container', { url });
      asset.on('load', () => {
        const ent = asset.resource.instantiateRenderEntity();
        root.addChild(ent);
        const aabb = new pc.BoundingBox(); let first = true;
        ent.findComponents('render').forEach((r) => r.meshInstances.forEach((mi) => { if (first) { aabb.copy(mi.aabb); first = false; } else aabb.add(mi.aabb); }));
        const mn = aabb.getMin(), mx = aabb.getMax();
        // aabb is in world space with the current rotation; undo it by framing in local terms
        const inv = root.getWorldTransform().clone().invert();
        const a = new pc.Vec3(), b = new pc.Vec3(); inv.transformPoint(mn, a); inv.transformPoint(mx, b);
        const lo = [Math.min(a.x, b.x), Math.min(a.y, b.y), Math.min(a.z, b.z)], hi = [Math.max(a.x, b.x), Math.max(a.y, b.y), Math.max(a.z, b.z)];
        bounds = [lo, hi]; frame(lo, hi);
        resolve({ type: 'mesh' });
      });
      asset.on('error', (e) => reject(new Error(String(e))));
      app.assets.add(asset); app.assets.load(asset);
    });
  }

  async function load(url, { kind, name, up = 'y' }) {
    setUp(up);
    const ext = (name.split('.').pop() || '').toLowerCase();
    if (kind === 'splat') return loadSplat(url, name);
    if (ext === 'glb' || ext === 'gltf') return loadGlb(url, name);
    const buf = await (await fetch(url)).arrayBuffer();
    if (ext === 'ply') return addMesh(parsePly(buf));
    if (ext === 'stl') return addMesh(parseStl(buf));
    if (ext === 'obj') return addMesh(parseObj(new TextDecoder().decode(buf)));
    throw new Error(`No viewer for .${ext} files`);
  }

  return {
    app, load, reset, setMode, setUp,
    get mode() { return st.mode; },
    destroy() {
      window.removeEventListener('keydown', kd); window.removeEventListener('keyup', ku);
      ro.disconnect();
      try { app.destroy(); } catch (e) { /* ignore */ }
      canvas.remove();
    },
  };
}

// ---------------------------------------------------------------- parsers

const TYPES = { char: ['getInt8', 1], int8: ['getInt8', 1], uchar: ['getUint8', 1], uint8: ['getUint8', 1], short: ['getInt16', 2], int16: ['getInt16', 2],
  ushort: ['getUint16', 2], uint16: ['getUint16', 2], int: ['getInt32', 4], int32: ['getInt32', 4], uint: ['getUint32', 4], uint32: ['getUint32', 4],
  float: ['getFloat32', 4], float32: ['getFloat32', 4], double: ['getFloat64', 8], float64: ['getFloat64', 8] };

export function parsePly(buf) {
  const bytes = new Uint8Array(buf);
  const headEnd = findSeq(bytes, 'end_header');
  if (headEnd < 0) throw new Error('Not a PLY file (no end_header)');
  let bodyStart = headEnd + 10;
  if (bytes[bodyStart] === 13) bodyStart++;
  if (bytes[bodyStart] === 10) bodyStart++;
  const head = new TextDecoder().decode(bytes.subarray(0, headEnd)).split(/\r?\n/);
  let format = 'ascii'; const elems = [];
  for (const l of head) {
    const t = l.trim().split(/\s+/);
    if (t[0] === 'format') format = t[1];
    else if (t[0] === 'element') elems.push({ name: t[1], count: +t[2], props: [] });
    else if (t[0] === 'property' && elems.length) {
      if (t[1] === 'list') elems[elems.length - 1].props.push({ name: t[4], list: true, ct: t[2], it: t[3] });
      else elems[elems.length - 1].props.push({ name: t[2], t: t[1] });
    }
  }
  const out = {};
  if (format === 'ascii') {
    const toks = new TextDecoder().decode(bytes.subarray(bodyStart)).split(/\s+/).filter(Boolean);
    let p = 0;
    for (const e of elems) {
      const cols = {}; e.props.forEach((pr) => { cols[pr.name] = pr.list ? [] : new Float64Array(e.count); });
      for (let i = 0; i < e.count; i++) for (const pr of e.props) {
        if (pr.list) { const n = +toks[p++]; const a = []; for (let k = 0; k < n; k++) a.push(+toks[p++]); cols[pr.name].push(a); }
        else cols[pr.name][i] = +toks[p++];
      }
      out[e.name] = cols;
    }
  } else {
    const le = format === 'binary_little_endian';
    const dv = new DataView(buf, bodyStart);
    let o = 0;
    for (const e of elems) {
      const cols = {}; e.props.forEach((pr) => { cols[pr.name] = pr.list ? [] : new Float32Array(e.count); });
      const simple = e.props.every((pr) => !pr.list);
      for (let i = 0; i < e.count; i++) {
        for (const pr of e.props) {
          if (pr.list) {
            const [cf, cs] = TYPES[pr.ct]; const n = dv[cf](o, le); o += cs;
            const [f, s] = TYPES[pr.it]; const a = new Array(n);
            for (let k = 0; k < n; k++) { a[k] = dv[f](o, le); o += s; }
            cols[pr.name].push(a);
          } else { const [f, s] = TYPES[pr.t]; cols[pr.name][i] = dv[f](o, le); o += s; }
        }
        if (simple && e.name !== 'vertex' && e.name !== 'face') { /* skip unknown elements quickly */ }
      }
      out[e.name] = cols;
    }
  }
  const v = out.vertex || {};
  const n = (v.x || []).length;
  const pos = new Float32Array(n * 3);
  for (let i = 0; i < n; i++) { pos[i * 3] = v.x[i]; pos[i * 3 + 1] = v.y[i]; pos[i * 3 + 2] = v.z[i]; }
  let nrm = null;
  if (v.nx) { nrm = new Float32Array(n * 3); for (let i = 0; i < n; i++) { nrm[i * 3] = v.nx[i]; nrm[i * 3 + 1] = v.ny[i]; nrm[i * 3 + 2] = v.nz[i]; } }
  let col = null;
  const R = v.red || v.r, G = v.green || v.g, B = v.blue || v.b;
  if (R && G && B) {
    col = new Uint8ClampedArray(n * 4);
    const sc = Math.max(R[0] || 0, G[0] || 0, B[0] || 0) <= 1 && R.some((x) => x > 0 && x < 1) ? 255 : 1;
    for (let i = 0; i < n; i++) { col[i * 4] = R[i] * sc; col[i * 4 + 1] = G[i] * sc; col[i * 4 + 2] = B[i] * sc; col[i * 4 + 3] = 255; }
  }
  const f = out.face && (out.face.vertex_indices || out.face.vertex_index);
  if (!f || !f.length) return { pos, col, points: true };
  const idx = [];
  for (const poly of f) for (let k = 1; k + 1 < poly.length; k++) idx.push(poly[0], poly[k], poly[k + 1]);
  return { pos, nrm, col, idx: n > 65535 ? Uint32Array.from(idx) : Uint16Array.from(idx) };
}

function findSeq(bytes, s) {
  const lim = Math.min(bytes.length, 1 << 20);
  outer: for (let i = 0; i < lim - s.length; i++) {
    for (let k = 0; k < s.length; k++) if (bytes[i + k] !== s.charCodeAt(k)) continue outer;
    return i;
  }
  return -1;
}

export function parseStl(buf) {
  const dv = new DataView(buf);
  const n = buf.byteLength >= 84 ? dv.getUint32(80, true) : 0;
  if (buf.byteLength === 84 + n * 50) {
    const pos = new Float32Array(n * 9);
    for (let i = 0; i < n; i++) {
      const o = 84 + i * 50 + 12;
      for (let k = 0; k < 9; k++) pos[i * 9 + k] = dv.getFloat32(o + k * 4, true);
    }
    const idx = new Uint32Array(n * 3); for (let i = 0; i < idx.length; i++) idx[i] = i;
    return { pos, idx };
  }
  const txt = new TextDecoder().decode(buf);
  const vs = [...txt.matchAll(/vertex\s+(\S+)\s+(\S+)\s+(\S+)/g)].map((m) => [+m[1], +m[2], +m[3]]).flat();
  const pos = Float32Array.from(vs);
  const idx = new Uint32Array(pos.length / 3); for (let i = 0; i < idx.length; i++) idx[i] = i;
  return { pos, idx };
}

export function parseObj(txt) {
  const v = [], idx = [];
  for (const line of txt.split('\n')) {
    const t = line.trim().split(/\s+/);
    if (t[0] === 'v') v.push(+t[1], +t[2], +t[3]);
    else if (t[0] === 'f') {
      const ids = t.slice(1).map((s) => { const k = parseInt(s.split('/')[0], 10); return k < 0 ? v.length / 3 + k : k - 1; });
      for (let k = 1; k + 1 < ids.length; k++) idx.push(ids[0], ids[k], ids[k + 1]);
    }
  }
  return { pos: Float32Array.from(v), idx: Uint32Array.from(idx) };
}
