// The usage number tile: ada.lovelace's usage updates live, then Claude Code changes to the katherine.johnson
// login. It runs only while it is on screen. Styles live in ring.css.
(() => {
  const host = document.querySelector('[data-limring]');
  if (!host) return;
  const calm = matchMedia('(prefers-reduced-motion: reduce)').matches;
  const LOW = 58, FROM = 76, TO = 65, ADA = 'ada.lovelace', KAT = 'katherine.johnson';

  const lerp = (a, b, t) => a + (b - a) * t;
  const sleep = ms => new Promise(r => setTimeout(r, ms));
  const lin = t => t, io = t => (t < .5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2);
  // A damped spring on a 0..1 clock: about 6% overshoot.
  const spring = t => 1 - Math.exp(-7 * t) * (Math.cos(8 * t) + 7 / 8 * Math.sin(8 * t));
  // Usage burns in bursts: monotonic, with faster and slower stretches.
  const burst = t => { const u = io(t); return u - Math.sin(u * Math.PI * 8) / (Math.PI * 8) * .55; };

  const STOP = Symbol('stop');
  let run = 0;
  const ctxFor = g => {
    const alive = () => g === run;
    const wait = ms => new Promise((res, rej) => setTimeout(() => (alive() ? res() : rej(STOP)), ms));
    const tw = (ms, fn, ease) => new Promise((res, rej) => {
      let t0 = 0;
      const f = now => {
        if (!alive()) return rej(STOP);
        if (!t0) t0 = now;
        const t = Math.min(1, (now - t0) / ms);
        fn(ease(t));
        if (t < 1) requestAnimationFrame(f); else res();
      };
      requestAnimationFrame(f);
    });
    return { alive, wait, tw };
  };

  const spell = (el, s) => { el.getAnimations({ subtree: true }).forEach(a => a.cancel()); el.innerHTML = [...s].map(c => `<span>${c}</span>`).join(''); };
  // Letters leave and arrive one by one, with a short blur.
  async function respell(ctx, el, s, gap = 14) {
    const old = [...el.children];
    old.forEach((c, i) => c.animate([{ opacity: 1, transform: 'none', filter: 'blur(0px)' }, { opacity: 0, transform: 'translateY(-.32em)', filter: 'blur(3px)' }], { duration: 200, delay: i * gap * .5, easing: 'cubic-bezier(.4,0,1,1)', fill: 'forwards' }));
    await sleep(200 + old.length * gap * .5);
    if (!ctx.alive()) return;
    spell(el, s);
    [...el.children].forEach((c, i) => c.animate([{ opacity: 0, transform: 'translateY(.42em)', filter: 'blur(4px)' }, { opacity: 1, transform: 'none', filter: 'blur(0px)' }], { duration: 580, delay: i * gap, easing: 'cubic-bezier(.22,1,.36,1)', fill: 'backwards' }));
  }
  const HID = { opacity: 0, filter: 'blur(6px)', transform: 'scale(.985)' }, SHOWN = { opacity: 1, filter: 'blur(0px)', transform: 'none' };
  async function fade(ctx, el, out) {
    const a = el.animate(out ? [SHOWN, HID] : [HID, SHOWN], { duration: out ? 380 : 620, easing: out ? 'cubic-bezier(.4,0,1,1)' : 'cubic-bezier(.22,1,.36,1)', fill: out ? 'forwards' : 'none' });
    await a.finished.catch(() => {});
    if (!ctx.alive()) throw STOP;
  }

  // Rolling digits: each column chases its odometer value, so 70 to 69 rolls one step, never the long way.
  function Roll(el, n) {
    const strip = `<span class="lr-rs">${[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0].map(d => `<i>${d}</i>`).join('')}</span>`;
    el.classList.add('lr-roll');
    el.innerHTML = `<span class="lr-rc">${strip}</span><span class="lr-rc">${strip}</span>`;
    const cols = [...el.children].map((c, k) => ({ s: c.firstChild, d: k ? 1 : 10, p: 0 }));
    let target = n, raf = 0, last = 0;
    const paint = () => cols.forEach(o => { const d = ((o.p % 10) + 10) % 10; o.s.style.transform = `translateY(${(-d / 11 * 100).toFixed(3)}%)`; });
    const step = now => {
      const dt = last ? Math.min(.05, (now - last) / 1000) : 1 / 60;
      last = now;
      let moving = false;
      cols.forEach(o => {
        const v = Math.floor(target / o.d);
        if (Math.abs(v - o.p) > 12) o.p = v - Math.sign(v - o.p) * 12;
        o.p += (v - o.p) * (1 - Math.exp(-dt * 13));
        if (Math.abs(v - o.p) < .003) o.p = v; else moving = true;
      });
      paint();
      if (moving) raf = requestAnimationFrame(step); else { raf = 0; last = 0; }
    };
    return {
      set(v, now) {
        target = Math.round(v);
        if (now) { cancelAnimationFrame(raf); raf = 0; last = 0; cols.forEach(o => { o.p = Math.floor(target / o.d); }); paint(); }
        else if (!raf) raf = requestAnimationFrame(step);
      },
    };
  }

  const src = (img, text, cls = '') => `<span class="lr-src${cls}"><img src="assets/${img}.webp" alt="">${text}</span>`;
  host.classList.add('lr');
  host.setAttribute('role', 'img');
  host.setAttribute('aria-label', 'The usage left updates live, then Claude Code changes from the ada.lovelace login to the katherine.johnson login.');
  host.innerHTML = `<div class="lr-st"><div class="lr-nm"><div class="lr-nm-hd">${src('tools/claude-code', 'Claude Code')}${src('icon-256', 'Now on the other login', ' lr-nm-msg')}</div>` +
    '<div class="lr-nm-big"><span class="lr-r"></span><span class="lr-nm-pc">%</span></div><div class="lr-nm-bar"><i></i><u></u></div>' +
    '<div class="lr-nm-ft"><span class="lr-nm-who lr-sp"></span><span class="lr-nm-sub">Session left</span></div></div></div>';
  const st = host.firstElementChild, $ = s => st.querySelector(s), roll = Roll($('.lr-r'), FROM), bar = $('.lr-nm-bar i'), who = $('.lr-nm-who'), hd = $('.lr-nm-hd');
  const fill = v => { bar.style.clipPath = `inset(0 ${(100 - v).toFixed(2)}% 0 0 round 2px)`; };
  const show = v => { roll.set(v); fill(v); };
  // Transitions are off here, so a reset never animates.
  const reset = () => { st.classList.add('lr-snap'); roll.set(FROM, true); fill(FROM); spell(who, ADA); hd.classList.remove('lr-x'); void st.offsetWidth; st.classList.remove('lr-snap'); };
  const cancel = () => st.getAnimations({ subtree: true }).forEach(a => a.cancel());

  async function story(ctx) {
    cancel();
    reset();
    await fade(ctx, st, false);
    await ctx.wait(450);
    await ctx.tw(6400, e => show(lerp(FROM, LOW, e)), burst);
    await ctx.wait(480);
    hd.classList.add('lr-x');
    await respell(ctx, who, KAT);
    roll.set(TO);
    await ctx.tw(1300, e => fill(lerp(LOW, TO, e)), spring);
    await ctx.tw(3600, e => show(lerp(TO, TO - 2, e)), lin);
    await fade(ctx, st, true);
  }

  let seen = false;
  function start() {
    const g = ++run;
    cancel();
    if (calm || !seen) return reset();
    const ctx = ctxFor(g);
    (async () => { for (;;) await story(ctx); })().catch(e => { if (e !== STOP && ctx.alive()) console.error(e); });
  }
  new IntersectionObserver(es => { const s = es[es.length - 1].isIntersecting; if (s !== seen) { seen = s; if (s) start(); else run++; } }, { threshold: .2 }).observe(host);
  let size = '';
  new ResizeObserver(() => { const s = `${host.clientWidth}x${host.clientHeight}`; if (size && s !== size && seen) start(); size = s; }).observe(host);
  start();
})();
