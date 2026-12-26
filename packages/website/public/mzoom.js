// The magnified top right corner of the display: bezel, rounded screen corner, menu bar ending at the clock.
// It rises in while the tile is on screen, and its numbers follow k-switch. Styles live in mzoom.css.
(() => {
  const root = document.querySelector('[data-mzoom]'), K = window.K;
  if (!root || !K) return;
  const tile = root.closest('.t');
  const RM = matchMedia('(prefers-reduced-motion: reduce)'), COL = matchMedia('(max-width: 820px)'), NARROW = matchMedia('(max-width: 560px)');
  const EASE = 'cubic-bezier(.22, 1, .36, 1)', CLOCK = '9:41 AM';
  const mk = cls => { const d = document.createElement('div'); d.className = cls; return d; };

  // The status item, with rolling digits. Every .mz-n of a tool rolls to its new value on k-switch.
  const pct = si => K.data[si].accounts[K.state[si]].windows[0][1];
  const GL = si => `<i class="k-gl" style="--g:var(--g-${K.data[si].icon === 'openai' ? 'openai' : 'claude'})"></i>`;
  const DIG = [...Array(10)].map((_, d) => `<i>${d}</i>`).join('');
  const odo = n => [...String(n)].map((d, k) => `<span class="mz-dc"><span style="--d:${d};--k:${k}">${DIG}</span></span>`).join('');
  const status = () => `<span class="mz-st">${K.data.map((_, si) => `${GL(si)}<span class="mz-n" data-si="${si}">${odo(pct(si))}<span>%</span></span>`).join('')}</span>`;
  function setNum(el, n) {
    const s = String(n), cols = [...el.querySelectorAll('.mz-dc')];
    if (cols.length !== s.length) { cols.forEach(c => c.remove()); el.insertAdjacentHTML('afterbegin', odo(n)); return; }
    cols.forEach((c, i) => c.firstElementChild.style.setProperty('--d', s[i]));
  }

  const box = mk('mz-o'), stage = mk('mz-stage mz-cor');
  box.append(stage); root.append(box);
  let mode = '';
  const draw = m => { mode = m; stage.innerHTML = `<div class="mz-cor-in"><div class="mz-bar">${status()}${m === 'full' ? K.MB.bat : ''}${K.MB.wifi}${m === 'full' ? K.MB.cc : ''}<span class="mz-clock">${CLOCK}</span></div></div>`; };
  // Lays the stage out at 1x, then magnifies it to fit: the row's height beside the copy, or a fixed height once the tile stacks.
  function layout() {
    const w = box.clientWidth, h = COL.matches ? 210 : box.clientHeight - 24, m = w < 420 ? 'sm' : 'full';
    if (m !== mode) draw(m);
    stage.style.zoom = 1;
    stage.style.zoom = Math.max(1, Math.min(2, (w - 16) / stage.offsetWidth, h / stage.offsetHeight)).toFixed(4);
  }
  function enter() {
    if (RM.matches) return;
    stage.animate([{ opacity: 0, transform: 'translateY(14px) scale(.97)', filter: 'blur(6px)' }, { opacity: 1, transform: 'none', filter: 'blur(0)' }], { duration: 850, easing: EASE, fill: 'backwards' });
    [...stage.querySelectorAll('.mz-bar > *')].reverse().forEach((n, i) => n.animate([{ opacity: 0, filter: 'blur(5px)', transform: 'translateY(3px) scale(.94)' }, { opacity: 1, filter: 'blur(0)', transform: 'none' }], { duration: 600, delay: 260 + i * 70, easing: EASE, fill: 'backwards' }));
  }
  let seen = false;
  new IntersectionObserver(es => { const s = es[es.length - 1].isIntersecting; if (s && !seen) { layout(); enter(); } seen = s; }, { threshold: .3 }).observe(tile);
  let rq = 0;
  const relayout = () => { if (rq) return; rq = requestAnimationFrame(() => { rq = 0; layout(); }); };
  new ResizeObserver(relayout).observe(root);
  document.fonts.ready.then(relayout);

  document.addEventListener('k-switch', e => {
    root.querySelectorAll(`.mz-n[data-si="${e.detail.si}"]`).forEach(n => setNum(n, e.detail.pct));
    if (seen) root.querySelectorAll('.mz-st').forEach(n => { n.classList.remove('hit'); void n.offsetWidth; n.classList.add('hit'); });
  });

  // On narrow screens the tile's menu bar drops app menus, as macOS does, so the status item stays visible.
  const clk = tile.querySelector('.mb-clock'), clkFull = clk && clk.innerHTML;
  const fitClock = () => { if (clk) clk.innerHTML = NARROW.matches ? CLOCK : clkFull; relayout(); };
  NARROW.addEventListener('change', fitClock);
  fitClock();
})();
