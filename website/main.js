import gsap from 'gsap';
import { ScrollTrigger } from 'gsap/ScrollTrigger';
import Lenis from 'lenis';

gsap.registerPlugin(ScrollTrigger);
window.__rocketReady = true;

const $ = (s, el = document) => el.querySelector(s);
const $$ = (s, el = document) => [...el.querySelectorAll(s)];
const root = document.documentElement;
// ?reduce and ?nogl let the fallbacks be checked without changing system settings.
const reduce = matchMedia('(prefers-reduced-motion: reduce)').matches || location.search.includes('reduce');
const coarse = matchMedia('(pointer: coarse)').matches;

if ('scrollRestoration' in history) history.scrollRestoration = 'manual';
scrollTo(0, 0);

// ── Colour: resolve tokens to rgb so GSAP can tween them ─────────
const probe = document.createElement('canvas').getContext('2d', { willReadFrequently: true });
const rgb = (css) => {
  probe.clearRect(0, 0, 1, 1); probe.fillStyle = '#000'; probe.fillStyle = css; probe.fillRect(0, 0, 1, 1);
  const [r, g, b] = probe.getImageData(0, 0, 1, 1).data; return `rgb(${r}, ${g}, ${b})`;
};
const tokenRGB = (name) => rgb(getComputedStyle(root).getPropertyValue(name).trim());
const GROUNDS = {
  dark:  { '--bg': '--dark',  '--ink': '--ink-on-dark',  '--muted': '--muted-on-dark',  '--line': '--line-on-dark',  '--hot': '--accent' },
  light: { '--bg': '--light', '--ink': '--ink-on-light', '--muted': '--muted-on-light', '--line': '--line-on-light', '--hot': '--accent-on-light' },
};
const ground = (name) => Object.fromEntries(Object.entries(GROUNDS[name]).map(([k, t]) => [k, tokenRGB(t)]));
gsap.set(root, ground('dark'));

// ── Smooth scroll on the one ticker ──────────────────────────────
const lenis = reduce ? null : new Lenis({ autoRaf: false, lerp: 0.1 });
if (lenis) {
  lenis.on('scroll', ScrollTrigger.update);
  gsap.ticker.add((time) => lenis.raf(time * 1000));
  lenis.stop();
}
gsap.ticker.lagSmoothing(0);

// ── Display type: fit hero lines, wrap lines in masks ────────────
function fitHero() {
  const lines = $$('.hero__title .ln');
  const vw = root.clientWidth;
  const target = vw * (vw < 760 ? 0.9 : 0.94);
  lines.forEach((l) => { l.style.fontSize = '100px'; l.style.width = 'max-content'; });
  const widest = Math.max(...lines.map((l) => l.getBoundingClientRect().width));
  lines.forEach((l) => { l.style.fontSize = `${(100 * target) / widest}px`; l.style.width = ''; });
}
function maskLines(el) {
  $$('.ln', el).forEach((ln) => {
    if (ln.querySelector('.ln-mask')) return;
    ln.innerHTML = `<span class="ln-mask"><span class="ln-in">${ln.innerHTML}</span></span>`;
  });
  return $$('.ln-in', el);
}
const reveal = (targets, opts = {}) => reduce
  ? gsap.from(targets, { opacity: 0, duration: 0.5, ...opts })
  : gsap.from(targets, { yPercent: 150, duration: 1.15, ease: 'expo.out', stagger: 0.09, ...opts });

// ── Loader: a countdown bound to real progress ───────────────────
const loaderNum = $('.loader__num');
let real = 0, shown = 0;
const done = (step) => { $(`[data-step="${step}"]`)?.classList.add('done'); real = Math.min(1, real + 1 / 3); };
const tickLoader = () => { shown += (real - shown) * 0.09; loaderNum.textContent = String(Math.max(0, 10 - Math.round(shown * 10))); };
gsap.ticker.add(tickLoader);
const minTime = new Promise((r) => setTimeout(r, reduce ? 300 : 1400));

const canvas = $('#stage');
let stage = null, rocket = null;

(async function boot() {
  await document.fonts.ready;
  done('fonts');
  fitHero();
  const heroLines = maskLines($('.hero__title'));
  gsap.set(heroLines, reduce ? { opacity: 0 } : { yPercent: 150 });

  try {
    if (location.search.includes('nogl')) throw new Error('WebGL disabled by ?nogl');
    const S = await import('./scene.js');
    stage = S.createStage(canvas);
    rocket = S.buildRocket();
    stage.scene.add(rocket.root);
    canvas.addEventListener('webglcontextlost', (e) => { e.preventDefault(); root.classList.add('no-webgl'); stage = null; });
    if (location.search.includes('debug')) window.__stage = stage;
    done('engine');
    applyPose(0);
    await stage.renderer.compileAsync(stage.scene, stage.camera);
    stage.renderer.render(stage.scene, stage.camera);
    done('shaders');
  } catch (err) {
    console.warn('WebGL unavailable, showing the HTML layer only.', err);
    root.classList.add('no-webgl');
    stage = null;
    real = 1;
  }

  buildScroll();
  await minTime;
  // Snap rather than wait on frames: a background tab gets none, and the count is cosmetic.
  shown = real;
  loaderNum.textContent = '0';

  gsap.timeline({ onComplete: () => { gsap.ticker.remove(tickLoader); lenis?.start(); $('.loader').remove(); } })
    .to('.loader__count', { yPercent: -120, duration: 0.7, ease: 'expo.in' }, 0.15)
    .to('.loader__label, .loader__steps', { opacity: 0, duration: 0.4 }, 0.15)
    .to('.loader', { autoAlpha: 0, duration: 0.6, ease: 'power2.out' }, 0.7)
    .fromTo(lift, { y: -2.6 }, { y: 0, duration: reduce ? 0.01 : 2.0, ease: 'expo.out' }, 0.65)
    .to(heroLines, reduce ? { opacity: 1, duration: 0.5 } : { yPercent: 0, duration: 1.3, ease: 'expo.out', stagger: 0.1 }, 0.9)
    .from('.hero__lede, .hero__hint, .hero__tag, .bar', { opacity: 0, y: reduce ? 0 : 14, duration: 0.9, ease: 'power3.out', stagger: 0.06 }, 1.3);
})();

// ── Poses ────────────────────────────────────────────────────────
// x and y are fractions of the half-viewport (+1 = right / top edge); s is
// relative to the shorter half-dimension, so the staging survives any aspect.
const DESKTOP = {
  hero:     { xf: 0,    yf: -0.04, rx: 0.12, ry: 0.5, rz: -0.1,  s: 0.96, flame: 0.45, solid: 1, wire: 0, pad: 0 },
  module:   { xf: -0.6, yf: 0.8,   rx: 0,    ry: 1.2, rz: 0.85,  s: 0.55,  flame: 1,    solid: 1, wire: 0, pad: 0 },
  address:  { xf: -1.2, yf: 2.1,   rx: 0,    ry: 1.6, rz: 0.6,   s: 0.55, flame: 1,    solid: 1, wire: 0, pad: 0 },
  hash:     { xf: 0.04, yf: 0,     rx: 0.3,  ry: 2.4, rz: 1.5708, s: 0.78, flame: 1,  solid: 1, wire: 0, pad: 0, anchor: '.hash__title .ln:last-child' },
  vault:    { xf: -2.3, yf: 0.1,   rx: 0.3,  ry: 3.4, rz: 1.5708, s: 0.78, flame: 1,  solid: 1, wire: 0, pad: 0 },
  voice:    { xf: 0.64, yf: -0.52, rx: 0,    ry: 4.2, rz: -0.8,  s: 0.36, flame: 1,    solid: 1, wire: 0, pad: 0 },
  dark:     { xf: 1.8,  yf: 1.8,   rx: 0,    ry: 5,   rz: -0.8,  s: 0.36, flame: 1,    solid: 1, wire: 0, pad: 0 },
  manifest: { xf: 0.42, yf: -0.02, rx: 0.15, ry: 5.6, rz: -0.12, s: 1.2,   flame: 0,    solid: 0, wire: 1, pad: 0 },
  launch:   { xf: 0.5,  yf: -0.04, rx: 0.08, ry: 6.6, rz: 0,     s: 0.92, flame: 0.22, solid: 1, wire: 0, pad: 1 },
};
const PHONE = {
  hero:     { s: 0.95, yf: -0.28 },
  module:   { xf: -0.55, yf: 0.85, s: 0.7 },
  voice:    { xf: 0.45, yf: -0.62, s: 0.55 },
  manifest: { xf: 0.25, s: 1.6 },
  launch:   { xf: 0.45, yf: -0.6, s: 0.85 },
};
const KEYS = ['xf', 'yf', 'rx', 'ry', 'rz', 's', 'flame', 'solid', 'wire', 'pad'];
const beats = $$('[data-beat]');
const phone = () => innerWidth / innerHeight < 0.8;

function poseFor(name) {
  const p = { ...DESKTOP[name], ...(phone() ? PHONE[name] : {}) };
  if (p.anchor) {
    // Put the rocket between the two lines of the hash headline at the
    // moment that section reaches the top of the viewport.
    const sec = $(`[data-beat="${name}"]`), a = $(p.anchor);
    const py = a.getBoundingClientRect().top - sec.getBoundingClientRect().top - a.getBoundingClientRect().height * 0.42;
    p.yf = 1 - (2 * py) / innerHeight;
  }
  return p;
}
const target = Object.fromEntries(KEYS.map((k) => [k, DESKTOP.hero[k]]));
const cur = { ...target };
const lift = { y: -2.6 };
function applyPose(i) { Object.assign(target, poseFor(beats[i].dataset.beat)); Object.assign(cur, target); }

const pointer = { x: 0, y: 0 };
if (!coarse) addEventListener('pointermove', (e) => { pointer.x = e.clientX / innerWidth - 0.5; pointer.y = e.clientY / innerHeight - 0.5; }, { passive: true });

let idleSpin = 0, wasVisible = true;
const governor = createGovernor();
gsap.ticker.add((time, deltaMs) => {
  if (!stage || document.hidden) return;
  const dt = Math.min(deltaMs / 1000, 0.1);
  const k = 1 - Math.exp(-dt * (reduce ? 30 : 6));
  for (const key of KEYS) cur[key] += (target[key] - cur[key]) * k;

  const { root: pose, spin, float, flameMat } = rocket;
  const base = Math.min(stage.halfH, stage.halfW * 1.25);
  pose.position.set(cur.xf * stage.halfW, (cur.yf + lift.y) * stage.halfH, 0);
  pose.rotation.set(cur.rx, 0, cur.rz);
  pose.scale.setScalar((cur.s * base) / 3.215);
  if (!reduce) idleSpin += dt * 0.22;
  spin.rotation.y = cur.ry + idleSpin;
  float.position.y = reduce ? 0 : Math.sin(time * 1.1) * 0.05;
  float.rotation.x += ((pointer.y * 0.18) - float.rotation.x) * k;
  float.rotation.z += ((-pointer.x * 0.18) - float.rotation.z) * k;
  flameMat.uniforms.uTime.value = reduce ? 0 : time;
  rocket.setLook(cur);

  // Skip the GPU entirely while the rocket is out of frame (one last clear on exit).
  const r = pose.scale.x * 4;
  const visible = Math.abs(pose.position.x) < stage.halfW + r && Math.abs(pose.position.y) < stage.halfH + r;
  if (visible || wasVisible) stage.renderer.render(stage.scene, stage.camera);
  wasVisible = visible;
  if (visible) governor(dt);
});

function createGovernor() {
  let acc = 0, frames = 0, slow = 0, trial = null, off = false;
  return (dt) => {
    if (off || dt > 0.25) return;
    acc += dt; frames++;
    if (acc < 1) return;
    const avg = (acc / frames) * 1000; acc = 0; frames = 0;
    if (trial) { if (avg > trial.before * 0.9) { stage.quality = trial.q; stage.resize(); off = true; } trial = null; return; }
    slow = avg > 22 ? slow + 1 : 0;
    if (slow < 2 || stage.quality <= 0.5) return;
    slow = 0; trial = { before: avg, q: stage.quality };
    stage.quality = Math.max(0.5, stage.quality * 0.85); stage.resize();
  };
}

// ── Scroll choreography ──────────────────────────────────────────
function buildScroll() {
  const now = $('.bar__now');

  // Rocket poses, scrubbed between consecutive beats.
  beats.slice(1).forEach((el, i) => {
    const from = beats[i].dataset.beat, to = el.dataset.beat;
    const fromVals = {}, toVals = {};
    for (const key of KEYS) { fromVals[key] = () => poseFor(from)[key]; toVals[key] = () => poseFor(to)[key]; }
    gsap.fromTo(target, fromVals, {
      ...toVals, ease: 'power1.inOut', immediateRender: false,
      scrollTrigger: { trigger: el, start: reduce ? 'top 50%' : 'top bottom', end: 'top top', scrub: reduce ? false : true, invalidateOnRefresh: true,
        toggleActions: reduce ? 'play none none reverse' : undefined },
    });
  });

  // Palette floods (beat 06's violet is the blinds, not a flood).
  beats.slice(1).forEach((el, i) => {
    const a = beats[i].dataset.ground, b = el.dataset.ground;
    if (a === b) return;
    const isAddress = el.dataset.beat === 'address';
    gsap.fromTo(root, ground(a), {
      ...ground(b), ease: 'none', immediateRender: false,
      scrollTrigger: { trigger: el, start: isAddress ? 'top 35%' : 'top 75%', end: isAddress ? 'top top' : 'top 25%', scrub: true },
    });
  });

  // Beat index in the bar
  beats.forEach((el, i) => ScrollTrigger.create({
    trigger: el, start: 'top 50%', end: 'bottom 50%',
    onToggle: (self) => { if (self.isActive) now.textContent = String(i + 1).padStart(2, '0'); },
  }));

  // Line reveals
  $$('[data-reveal="lines"]').forEach((el) => {
    const lines = maskLines(el);
    reveal(lines, { scrollTrigger: { trigger: el, start: 'top 82%', once: true } });
  });

  module02(); address03(); hash04(); voice06(); dark07(); manifest08(); launch09();
  ScrollTrigger.refresh();
}

// 02 — the build, clock at 10×
function module02() {
  const lines = $$('.term__line'), secs = $('.term__secs');
  if (reduce) { gsap.set(lines, { opacity: 1 }); secs.textContent = '32.8'; return; }
  const clock = { v: 0 };
  gsap.timeline({ scrollTrigger: { trigger: '.term', start: 'top 70%', once: true } })
    .to(lines, { opacity: 1, duration: 0.01, stagger: 3.28 / lines.length })
    .to(clock, { v: 32.8, duration: 3.28, ease: 'none', onUpdate: () => { secs.textContent = clock.v.toFixed(1); } }, 0);
}

// 03 — pinned: clip reveal, then three states of the address bar
function address03() {
  gsap.fromTo('.address__panel', { clipPath: 'circle(0% at 50% 58%)' }, {
    clipPath: 'circle(150% at 50% 58%)', ease: 'none',
    scrollTrigger: { trigger: '#address', start: 'top bottom', end: 'top 5%', scrub: true },
  });
  const texts = $$('.urlbar__text'), steps = $$('.steps li'), bar = $('.urlbar');
  let shownStep = -1;
  const setStep = (s) => {
    if (s === shownStep) return; shownStep = s;
    texts.forEach((t) => t.classList.toggle('is-on', +t.dataset.state === s));
    steps.forEach((t) => t.classList.toggle('is-on', +t.dataset.step === s));
    bar.classList.toggle('is-focus', s === 2);
    if (!reduce) gsap.fromTo(texts[s], { opacity: 0, y: 8 }, { opacity: 1, y: 0, duration: 0.5, ease: 'power3.out' });
  };
  setStep(0);
  ScrollTrigger.create({
    trigger: '#address', start: 'top top', end: 'bottom bottom',
    onUpdate: (self) => setStep(self.progress < 0.34 ? 0 : self.progress < 0.67 ? 1 : 2),
  });
}

// 04 — the fingerprint leaves, the file stays
function hash04() {
  const hex = '7c3f9a0e5b21d84c6f0a93e2b75d1c48e09f6a3b2d7c15e8a40f96b3d2e17c5a';
  const str = $('.hash__str');
  const groups = hex.match(/.{8}/g).join(' ');
  if (reduce) { str.textContent = groups; return; }
  const n = { v: 0 };
  gsap.timeline({ scrollTrigger: { trigger: '.hash__art', start: 'top 80%', once: true } })
    .to(n, { v: groups.length, duration: 1.4, ease: 'none', onUpdate: () => { str.textContent = groups.slice(0, Math.round(n.v)); } })
    .to(str, { x: 60, opacity: 0, duration: 0.7, ease: 'power3.in' }, '+=0.9')
    .add(() => { str.textContent = groups; })
    .set(str, { x: 0 })
    .to(str, { opacity: 1, duration: 0.6 });
}

// 06 — the number lands, then the voice starts under it
function voice06() {
  const svg = $('.wave'), N = 72, W = 640, H = 80, bw = W / N;
  for (let i = 0; i < N; i++) {
    const env = Math.sin((i / N) * Math.PI) ** 0.6 * (0.45 + 0.55 * Math.abs(Math.sin(i * 0.9) * Math.cos(i * 0.37)));
    const h = Math.max(3, env * H);
    svg.insertAdjacentHTML('beforeend', `<rect x="${i * bw + bw * 0.2}" y="${(H - h) / 2}" width="${bw * 0.6}" height="${h}" rx="${bw * 0.3}"/>`);
  }
  const rects = $$('rect', svg), digits = $('.voice__digits');
  // Blinds close in over the vault, open again onto the dark-mode beat.
  gsap.fromTo('.blinds i', { scaleY: 0, transformOrigin: '50% 100%' }, { scaleY: 1, ease: 'none', stagger: 0.05, immediateRender: false,
    scrollTrigger: { trigger: '#voice', start: 'top 92%', end: 'top 30%', scrub: true } });
  gsap.fromTo('.blinds i', { scaleY: 1, transformOrigin: '50% 0%' }, { scaleY: 0, ease: 'none', stagger: 0.05, immediateRender: false,
    scrollTrigger: { trigger: '#dark', start: 'top 85%', end: 'top 20%', scrub: true } });
  if (reduce) return;
  const n = { v: 0 };
  gsap.set(rects, { scaleY: 0.05 });
  const tl = gsap.timeline({ scrollTrigger: { trigger: '.voice__num', start: 'top 75%', once: true } })
    .to(n, { v: 169, duration: 1.1, ease: 'expo.out', onUpdate: () => { digits.textContent = Math.round(n.v); } })
    .to(rects, { scaleY: 1, duration: 0.5, ease: 'back.out(2)', stagger: 0.012 }, 0.5);
  gsap.set(digits, { textContent: '0' });
  // A gentle speaking loop while the beat is on screen.
  const talk = gsap.to(rects, { scaleY: () => gsap.utils.random(0.35, 1.1), duration: 0.28, ease: 'sine.inOut', stagger: { each: 0.01, from: 'random' }, repeat: -1, repeatRefresh: true, yoyo: true, paused: true });
  ScrollTrigger.create({ trigger: '#voice', start: 'top 60%', end: 'bottom 30%', onToggle: (s) => (s.isActive && tl.progress() === 1 ? talk.play() : talk.pause()) });
  tl.eventCallback('onComplete', () => talk.play());
}

// 07 — the one invitation to play
function dark07() {
  const spec = $('.specimen'), range = $('.specimen__range');
  const set = (v) => spec.style.setProperty('--split', `${v}%`);
  range.addEventListener('input', () => set(range.value));
  if (reduce) return;
  const s = { v: 50 };
  gsap.timeline({ scrollTrigger: { trigger: spec, start: 'top 65%', once: true } })
    .to(s, { v: 18, duration: 0.9, ease: 'power3.inOut', onUpdate: () => set(s.v) })
    .to(s, { v: 62, duration: 1.1, ease: 'power3.inOut', onUpdate: () => set(s.v) })
    .add(() => { range.value = 62; });
}

// 08 — rows light up as they cross the middle of the screen
function manifest08() {
  $$('.row').forEach((row) => ScrollTrigger.create({ trigger: row, start: 'top 62%', end: 'bottom 42%', toggleClass: 'is-on' }));
}

function launch09() {
  const btn = $('.cmd__copy');
  btn.addEventListener('click', async () => {
    try { await navigator.clipboard.writeText($('.cmd code').textContent.trim()); btn.textContent = 'Copied'; }
    catch { btn.textContent = 'Select ↑'; }
    setTimeout(() => { btn.textContent = 'Copy'; }, 1800);
  });
}

// Pause the world in a background tab; Lenis and the ticker resume together.
document.addEventListener('visibilitychange', () => { if (!document.hidden && stage) stage.dirty = true; });
