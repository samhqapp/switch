// Every limit, live: a widget with a ring for each account and a small widget for each tool, beside the login
// change tile. It follows the tile's k-auto events:
//   { phase: 'reset', pct: 76 }  ada.lovelace is the default again, Session 76%
//   { pct: n }                   ada.lovelace's Claude Code Session goes from 76 to 58
//   { phase: 'switch' }          Switch makes katherine.johnson the default
(() => {
  const root = document.querySelector('[data-meters]');
  if (!root) return;
  const LIM = [
    { name: 'Claude Code', icon: 'claude-code', color: '#D97757', accounts: [
      { email: 'ada.lovelace@example', on: 1, windows: [['Session', 76, '3h 19m'], ['Weekly', 41, '2d 3h']] },
      { email: 'katherine.johnson@example', windows: [['Session', 65, '1h 59m'], ['Weekly', 58, '4d 6h']] },
    ] },
    { name: 'Codex CLI', icon: 'openai', color: '#10A37F', accounts: [
      { email: 'grace.hopper@example', on: 1, windows: [['Session', 59, '1h 29m'], ['Weekly', 12, '5d 12h']] },
      { email: 'linus.torvalds@example', windows: [['Weekly', 33, '2d 23h']] },
    ] },
  ];
  const RM = matchMedia('(prefers-reduced-motion: reduce)');
  // The app turns a bar red at 90% used, so 10% left or less is low.
  const isLow = v => v <= 10;
  const [CL, CX] = LIM, [ADA, KAT] = CL.accounts, GRACE = CX.accounts[0];
  const nick = a => a.email.split('@')[0];
  const check = '<svg class="lm5-ck" viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2 6.4 4.8 9 10 3"/></svg>';
  // The small macOS progress indicator: eight spokes, stepped round in 45 degree turns.
  const spin = `<svg class="lmx-sp lm5-sp" viewBox="0 0 16 16" aria-hidden="true">${[...Array(8)].map((_, i) => `<path d="M8 1.8v2.9" transform="rotate(${i * 45} 8 8)" stroke-opacity="${(0.22 + i * 0.11).toFixed(2)}"/>`).join('')}</svg>`;
  const tile = s => `<img src="assets/tools/${s.icon}.webp" alt="">`;
  // Seconds to each Session reset, counted down once a second.
  const left = new Map();
  LIM.forEach(s => s.accounts.forEach(a => a.windows.forEach(([w, , t]) => left.set(nick(a) + w, t.split(' ').reduce((n, p) => n + parseInt(p, 10) * { d: 86400, h: 3600, m: 60 }[p.slice(-1)], 0) + 37))));
  const short = s => { const d = Math.floor(s / 86400), h = Math.floor(s / 3600) % 24, m = Math.floor(s / 60) % 60; return d ? `${d}d ${h}h` : h ? `${h}h ${m}m` : `${m}m`; };
  setInterval(() => { left.forEach((s, k) => left.set(k, Math.max(0, s - 1))); root.querySelectorAll('[data-t]').forEach(n => { n.textContent = short(left.get(n.dataset.t)); }); }, 1000);
  const pct = (n, v) => { n.textContent = v + '%'; };
  const num = (n, v) => { n.textContent = v; };
  const set = (n, v, out) => { cancelAnimationFrame(n.raf); n.v = v; out(n, v); };
  const count = (n, to, out) => {
    const from = n.v ?? (parseInt(n.textContent, 10) || to);
    cancelAnimationFrame(n.raf); n.v = to;
    if (RM.matches || from === to) return out(n, to);
    const t0 = performance.now();
    const f = now => { const t = Math.min(1, (now - t0) / 700); out(n, Math.round(from + (to - from) * (1 - Math.pow(1 - t, 3)))); if (t < 1) n.raf = requestAnimationFrame(f); };
    n.raf = requestAnimationFrame(f);
  };
  // A name or value that changes fades and blurs out, then back in, as text does in the app.
  const fade = (n, html) => { if (n.innerHTML === html) return; n.classList.add('lmx-out'); clearTimeout(n.ft); n.ft = setTimeout(() => { n.innerHTML = html; n.classList.remove('lmx-out'); }, RM.matches ? 0 : 170); };

  const ring = (p, c, d) => `<svg viewBox="0 0 64 64" aria-hidden="true"><circle class="lm5-tr" cx="32" cy="32" r="28"/><circle class="lm5-v${isLow(p) ? ' low' : ''}" cx="32" cy="32" r="28" pathLength="100" style="--v:${p};--c:${c};--d:${d}"/></svg>`;
  const cells = LIM.flatMap((s, si) => s.accounts.map((a, ai) => { const p = a.windows[0][1]; return `<div class="lm5-a${a.on ? ' on' : ''}"><span class="lm5-ring">${ring(p, s.color, si * 2 + ai)}${tile(s)}</span><b>${p}%</b><span class="lm5-n"><span class="lm5-m">${check}${spin}</span><span>${nick(a)}</span></span></div>`; })).join('');
  const who = a => `<b>${nick(a)}</b><span>Resets in <span data-t="${nick(a)}Session">${short(left.get(nick(a) + 'Session'))}</span></span>`;
  const small = (s, a, d) => `<div class="lm5-w lm5-s lmx-in" style="--d:${d}"><div class="lm5-h">${tile(s)}${s.name}</div><div class="lm5-big"><b>${a.windows[0][1]}</b>%</div><div class="lm5-cap">Session left</div>` +
    `<div class="lm5-wk"><span>Weekly</span><span class="lm5-b"><i class="lmx-wipe${isLow(a.windows[1][1]) ? ' low' : ''}" style="--w:${a.windows[1][1]}%;--c:${s.color};--d:${d + 4}"></i></span><b>${a.windows[1][1]}%</b></div><div class="lm5-who lmx-fd">${who(a)}</div></div>`;
  root.innerHTML = `<div class="lmo lmx"><div class="lm5"><div class="lm5-w lm5-md lmx-in">${cells}</div>${small(CL, ADA, 2)}${small(CX, GRACE, 3)}</div></div>`;

  const [A, B] = root.querySelectorAll('.lm5-a'), arc = A.querySelector('.lm5-v'), arcNum = A.querySelector('b');
  const card = root.querySelector('.lm5-s'), big = card.querySelector('.lm5-big b'), wk = card.querySelector('.lm5-wk'), name = card.querySelector('.lm5-who');
  let cur = ADA, timer;
  const ringTo = v => { arc.style.setProperty('--v', v); arc.classList.toggle('low', isLow(v)); arcNum.textContent = v + '%'; };
  const low = v => card.classList.toggle('low', isLow(v));
  const show = (a, v) => { cur = a; count(big, v, num); low(v); wk.querySelector('i').style.setProperty('--w', a.windows[1][1] + '%'); count(wk.querySelector('b'), a.windows[1][1], pct); fade(name, who(a)); };
  // The drain, then the switch (the new default shows a spinner, and its check 0.8 s later), then the reset.
  document.addEventListener('k-auto', ({ detail: d }) => {
    if (d.phase === 'reset') { clearTimeout(timer); B.classList.remove('on', 'busy'); A.classList.add('on'); ringTo(d.pct); show(ADA, d.pct); return; }
    if (d.pct != null) { ringTo(d.pct); if (cur === ADA) { set(big, d.pct, num); low(d.pct); } }
    if (d.phase === 'switch') {
      A.classList.remove('on'); B.classList.add('busy');
      timer = setTimeout(() => { B.classList.remove('busy'); B.classList.add('on'); show(KAT, KAT.windows[0][1]); }, 800);
    }
  });
})();
