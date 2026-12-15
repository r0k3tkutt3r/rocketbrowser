// The stage: one renderer, one scene, one rocket. Built from primitives so the
// site ships no model file (the app ships no image assets either).
import * as THREE from 'three';
import { RoomEnvironment } from 'three/addons/environments/RoomEnvironment.js';

const MAX_DPR = 1.5;
const MAX_PIXELS = 2560 * 1440;
const FOV = 30;
const CAM_Z = 12;

// Resolve any CSS colour (oklch, color-mix…) to a THREE.Color through a 1px canvas.
const probe = document.createElement('canvas').getContext('2d', { willReadFrequently: true });
export function cssColor(value) {
  probe.clearRect(0, 0, 1, 1);
  probe.fillStyle = '#000';
  probe.fillStyle = value;
  probe.fillRect(0, 0, 1, 1);
  const [r, g, b] = probe.getImageData(0, 0, 1, 1).data;
  return new THREE.Color(`rgb(${r},${g},${b})`);
}
const token = (name) => cssColor(getComputedStyle(document.documentElement).getPropertyValue(name).trim());

export function createStage(canvas) {
  const renderer = new THREE.WebGLRenderer({ canvas, alpha: true, antialias: true, stencil: false, powerPreference: 'high-performance' });
  renderer.outputColorSpace = THREE.SRGBColorSpace;
  renderer.toneMapping = THREE.NeutralToneMapping; // keeps the icon's violet on-token
  renderer.setClearColor(0x000000, 0);

  const scene = new THREE.Scene();
  const camera = new THREE.PerspectiveCamera(FOV, 1, 0.1, 100);
  camera.position.set(0, 0, CAM_Z);

  const pmrem = new THREE.PMREMGenerator(renderer);
  scene.environment = pmrem.fromScene(new RoomEnvironment(), 0.04).texture;
  scene.environmentIntensity = 0.9;
  pmrem.dispose();

  const key = new THREE.DirectionalLight(0xffffff, 1.6);
  key.position.set(4, 6, 8);
  const rim = new THREE.DirectionalLight(token('--orchid'), 2.2);
  rim.position.set(-6, 2, -5);
  scene.add(key, rim);

  const stage = { renderer, scene, camera, quality: 1, dirty: true, halfW: 1, halfH: 1 };

  stage.resize = () => {
    const w = canvas.clientWidth, h = canvas.clientHeight;
    let dpr = Math.min(window.devicePixelRatio || 1, MAX_DPR) * stage.quality;
    const px = w * h * dpr * dpr;
    if (px > MAX_PIXELS) dpr *= Math.sqrt(MAX_PIXELS / px);
    renderer.setPixelRatio(dpr);
    renderer.setSize(w, h, false);
    camera.aspect = w / h;
    camera.updateProjectionMatrix();
    stage.halfH = Math.tan(THREE.MathUtils.degToRad(FOV / 2)) * CAM_Z;
    stage.halfW = stage.halfH * camera.aspect;
    stage.dirty = true;
  };
  let t;
  addEventListener('resize', () => { clearTimeout(t); t = setTimeout(stage.resize, 120); });
  stage.resize();
  return stage;
}

// ── The rocket ───────────────────────────────────────────────

function latheFrom(ctrl, samples = 40, segments = 72) {
  const pts = new THREE.SplineCurve(ctrl.map(([r, y]) => new THREE.Vector2(r, y))).getPoints(samples);
  return new THREE.LatheGeometry(pts, segments);
}

// Rings at even heights along the profile plus meridians, as one LineSegments buffer.
function latheLines(ctrl, rings, meridians, around = 64) {
  const curve = new THREE.SplineCurve(ctrl.map(([r, y]) => new THREE.Vector2(r, y)));
  const pts = []; const prof = curve.getPoints(48);
  for (let i = 0; i <= rings; i++) {
    const p = curve.getPoint(i / rings);
    for (let j = 0; j < around; j++) {
      const a = (j / around) * Math.PI * 2, b = ((j + 1) / around) * Math.PI * 2;
      pts.push(Math.cos(a) * p.x, p.y, Math.sin(a) * p.x, Math.cos(b) * p.x, p.y, Math.sin(b) * p.x);
    }
  }
  for (let m = 0; m < meridians; m++) {
    const a = (m / meridians) * Math.PI * 2;
    for (let i = 0; i < prof.length - 1; i++) {
      const p = prof[i], q = prof[i + 1];
      pts.push(Math.cos(a) * p.x, p.y, Math.sin(a) * p.x, Math.cos(a) * q.x, q.y, Math.sin(a) * q.x);
    }
  }
  return new THREE.BufferGeometry().setAttribute('position', new THREE.Float32BufferAttribute(pts, 3));
}

const FLAME_VERT = /* glsl */`
  uniform float uTime; uniform float uPower;
  varying float vAlong; varying vec3 vN; varying vec3 vView;
  void main() {
    vec3 p = position;
    float along = clamp(-p.y / 2.4, 0.0, 1.0);          // 0 at the nozzle, 1 at the tip
    float flick = sin(uTime * 31.0 + along * 9.0) * 0.06 + sin(uTime * 17.0 - along * 5.0) * 0.05;
    p.xz *= 1.0 + flick * along;
    p.y *= mix(0.35, 1.0, uPower) * (1.0 + 0.08 * sin(uTime * 23.0));
    vAlong = along;
    vec4 mv = modelViewMatrix * vec4(p, 1.0);
    vN = normalize(normalMatrix * normal);
    vView = normalize(-mv.xyz);
    gl_Position = projectionMatrix * mv;
  }`;
const FLAME_FRAG = /* glsl */`
  uniform vec3 uColor; uniform vec3 uCore; uniform float uPower; uniform float uOpacity;
  varying float vAlong; varying vec3 vN; varying vec3 vView;
  void main() {
    float facing = pow(abs(dot(normalize(vN), normalize(vView))), 1.6); // bright where we look through it
    vec3 col = mix(uCore, uColor, smoothstep(0.0, 0.45, vAlong));
    float a = facing * (1.0 - smoothstep(0.15, 1.0, vAlong)) * uPower * uOpacity;
    gl_FragColor = vec4(col * (1.0 + 1.5 * (1.0 - vAlong)), a);
  }`;

export function buildRocket() {
  const accent = token('--accent');
  const solids = [];

  const ceramic = new THREE.MeshStandardMaterial({ color: token('--light'), roughness: 0.32, metalness: 0.0 });
  const nose = new THREE.MeshStandardMaterial({ color: token('--orchid'), roughness: 0.28, metalness: 0.15 });
  const fin = new THREE.MeshStandardMaterial({ color: token('--violet'), roughness: 0.35, metalness: 0.2 });
  const metal = new THREE.MeshStandardMaterial({ color: 0x2a2340, roughness: 0.28, metalness: 1.0 });
  const glass = new THREE.MeshStandardMaterial({ color: 0x1a1230, roughness: 0.04, metalness: 0.4, emissive: token('--orchid'), emissiveIntensity: 0.18 });
  const materials = [ceramic, nose, fin, metal, glass];
  materials.forEach((m) => { m.transparent = true; });

  const rocket = new THREE.Group();
  const add = (geo, mat, setup) => { const m = new THREE.Mesh(geo, mat); setup?.(m); rocket.add(m); solids.push(m); return m; };

  add(latheFrom([[0.40, -1.20], [0.55, -0.85], [0.615, -0.2], [0.605, 0.5], [0.53, 1.0]]), ceramic);
  add(latheFrom([[0.53, 0.995], [0.43, 1.38], [0.26, 1.72], [0.001, 1.99]]), nose);
  add(new THREE.CircleGeometry(0.40, 48), metal, (m) => { m.rotation.x = Math.PI / 2; m.position.y = -1.2; });
  add(latheFrom([[0.29, -1.16], [0.33, -1.34], [0.47, -1.64]], 16, 48), metal, (m) => { m.material = metal; m.geometry.computeVertexNormals(); });
  metal.side = THREE.DoubleSide;
  add(new THREE.TorusGeometry(0.612, 0.018, 8, 72), metal, (m) => { m.rotation.x = Math.PI / 2; m.position.y = -0.35; });
  add(new THREE.TorusGeometry(0.19, 0.04, 12, 40), metal, (m) => { m.position.set(0, 0.42, 0.6); m.rotation.x = -0.08; });
  add(new THREE.CircleGeometry(0.17, 40), glass, (m) => { m.position.set(0, 0.42, 0.618); m.rotation.x = -0.08; });

  const finShape = new THREE.Shape();
  finShape.moveTo(0.45, -0.15);
  finShape.quadraticCurveTo(0.78, -0.55, 0.98, -1.18);
  finShape.lineTo(1.0, -1.52);
  finShape.quadraticCurveTo(0.8, -1.32, 0.42, -1.18);
  finShape.closePath();
  const finGeo = new THREE.ExtrudeGeometry(finShape, { depth: 0.07, bevelEnabled: true, bevelSize: 0.02, bevelThickness: 0.02, bevelSegments: 2, curveSegments: 16 });
  finGeo.translate(0, 0, -0.035);
  for (let i = 0; i < 3; i++) add(finGeo, fin, (m) => { m.rotation.y = (i / 3) * Math.PI * 2 + Math.PI / 2; });

  // Blueprint register (beat 08): the hull as drafted rings and meridians, the fins
  // and porthole as outlines. EdgesGeometry alone finds almost nothing on a smooth lathe.
  const wireMat = new THREE.LineBasicMaterial({ color: token('--dark'), transparent: true, opacity: 0, depthWrite: false });
  const blueprint = new THREE.Group();
  const hull = [[0.40, -1.20], [0.55, -0.85], [0.615, -0.2], [0.605, 0.5], [0.53, 1.0], [0.43, 1.38], [0.26, 1.72], [0.001, 1.99]];
  blueprint.add(new THREE.LineSegments(latheLines(hull, 14, 12), wireMat));
  blueprint.add(new THREE.LineSegments(latheLines([[0.29, -1.16], [0.33, -1.34], [0.47, -1.64]], 3, 12), wireMat));
  const port = new THREE.LineSegments(new THREE.EdgesGeometry(new THREE.CircleGeometry(0.19, 32)), wireMat);
  port.position.set(0, 0.42, 0.62); blueprint.add(port);
  for (let i = 0; i < 3; i++) {
    const e = new THREE.LineSegments(new THREE.EdgesGeometry(finGeo, 30), wireMat);
    e.rotation.y = (i / 3) * Math.PI * 2 + Math.PI / 2; blueprint.add(e);
  }
  rocket.add(blueprint);

  // Flame: the only thing on the page that glows.
  const flameMat = new THREE.ShaderMaterial({
    vertexShader: FLAME_VERT, fragmentShader: FLAME_FRAG,
    uniforms: { uTime: { value: 0 }, uPower: { value: 0.5 }, uOpacity: { value: 1 }, uColor: { value: accent }, uCore: { value: new THREE.Color(0xfff4e0) } },
    transparent: true, depthWrite: false, blending: THREE.AdditiveBlending, toneMapped: false, side: THREE.DoubleSide,
  });
  const flameGeo = new THREE.ConeGeometry(0.4, 2.4, 40, 24, true);
  flameGeo.rotateX(Math.PI);           // apex down
  flameGeo.translate(0, -1.2, 0);      // base at the origin, tip at y = -2.4
  const flame = new THREE.Mesh(flameGeo, flameMat);
  flame.position.y = -1.6;
  const inner = new THREE.Mesh(flameGeo, flameMat);
  inner.scale.set(0.5, 0.7, 0.5);
  flame.add(inner);
  rocket.add(flame);

  // Launch pad shadow (beat 09)
  const shadowTex = (() => {
    const c = document.createElement('canvas'); c.width = c.height = 128;
    const g = c.getContext('2d'); const r = g.createRadialGradient(64, 64, 0, 64, 64, 64);
    r.addColorStop(0, 'rgba(0,0,0,.65)'); r.addColorStop(1, 'rgba(0,0,0,0)');
    g.fillStyle = r; g.fillRect(0, 0, 128, 128);
    return new THREE.CanvasTexture(c);
  })();
  const pad = new THREE.Mesh(new THREE.PlaneGeometry(3.2, 3.2), new THREE.MeshBasicMaterial({ map: shadowTex, transparent: true, depthWrite: false, opacity: 0 }));
  pad.rotation.x = -Math.PI / 2;
  pad.position.y = -1.66;

  // pose → spin → float → rocket. The pose group takes scroll staging, spin the
  // idle turn about the long axis, float the bob, so none of them fight.
  const float = new THREE.Group(); float.add(rocket);
  const spin = new THREE.Group(); spin.add(float);
  const pose = new THREE.Group(); pose.add(spin, pad);

  return {
    root: pose, spin, float, flameMat, pad,
    setLook({ solid, wire, flame: power, pad: padOpacity }) {
      for (const m of materials) { m.opacity = solid; m.depthWrite = solid > 0.98; }
      rocket.children.forEach((c) => { if (c.isMesh && c !== flame) c.visible = solid > 0.01; });
      wireMat.opacity = wire * 0.32;
      blueprint.visible = wire > 0.01;
      flameMat.uniforms.uPower.value = power;
      flame.visible = power > 0.01;
      pad.material.opacity = padOpacity;
      pad.visible = padOpacity > 0.01;
    },
  };
}
