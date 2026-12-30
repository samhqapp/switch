// The report cards of the comparison table. A click, Enter or Space on the words opens the card and keeps it open; the pointer alone opens it until it leaves.
// Esc, a click outside, the close button and Tab past the last link close it. The card lives at the end of <body> and is placed in the window, so the table never cuts it.
(() => {
  const words = [...document.querySelectorAll('.rp-t')]; if (!words.length) return;
  const M = 12, dim = document.querySelector('.mdim'), card = (t) => document.getElementById(t.getAttribute('aria-controls'));
  let open = null, kept = false, timer;
  const place = () => {
    const c = card(open), r = open.getBoundingClientRect(), cx = open.closest('.cx'), W = document.documentElement.clientWidth, H = innerHeight;
    // The words went under the Switch column or out of the table or the window: the card has nothing to point at.
    if (r.right < cx.querySelector('.cx-card').getBoundingClientRect().right || r.left > cx.getBoundingClientRect().right || r.bottom < 0 || r.top > H) return close();
    const w = c.offsetWidth, h = c.offsetHeight, below = r.bottom + 8, above = r.top - 8 - h, fit = (v, max, m = M) => Math.max(m, Math.min(v, max - m));
    // Below the words, else above them, else beside them, so the words stay in view. On a narrow window with no room at all it covers them.
    let x = fit(r.left - 16, W - w, W <= 560 ? 18 : M), y = below;
    if (below + h > H - M) {
      if (above >= M) y = above;
      else { y = fit(r.top - 16, H - h); if (r.right + 12 + w <= W - M) x = r.right + 12; else if (r.left - 12 - w >= M) x = r.left - 12 - w; }
    }
    c.style.left = x + 'px'; c.style.top = y + 'px';
    c.style.transformOrigin = `${r.left + r.width / 2 - x}px ${r.top + r.height / 2 - y}px`; // it grows out of the words
  };
  const close = (back) => {
    if (!open) return;
    const t = open; open = null; clearTimeout(timer);
    card(t).classList.remove('on'); if (kept) dim.classList.remove('on'); t.setAttribute('aria-expanded', 'false');
    if (back) t.focus({ preventScroll: true });
  };
  const show = (t, keep, focus = keep) => {
    if (open !== t) close();
    clearTimeout(timer); open = t; kept = keep; place(); if (!open) return;
    card(t).classList.add('on'); t.setAttribute('aria-expanded', 'true');
    // Only a card that stays dims the page. Under a card the pointer opened, the dim layer would cover the words and close it again.
    if (keep) { dim.classList.remove('under'); dim.classList.add('on'); }
    if (focus) card(t).focus({ preventScroll: true });
  };
  const later = () => { clearTimeout(timer); if (open && !kept) timer = setTimeout(close, 220); };
  for (const t of words) {
    const c = card(t);
    t.addEventListener('click', (e) => { e.preventDefault(); open === t && kept ? close(true) : show(t, true); });
    t.addEventListener('keydown', (e) => { if (e.key === ' ') { e.preventDefault(); t.click(); } });
    if (matchMedia('(hover: hover)').matches) {
      t.addEventListener('pointerenter', (e) => { clearTimeout(timer); if (e.pointerType === 'mouse' && (!open || !kept && open !== t)) timer = setTimeout(() => show(t, false), 120); });
      t.addEventListener('pointerleave', later); c.addEventListener('pointerleave', later); c.addEventListener('pointerenter', () => clearTimeout(timer));
    }
    c.querySelector('.rp-x').addEventListener('click', () => close(true));
    // The card is the last thing in the page, so Tab at its ends goes back to the words in the table.
    c.addEventListener('keydown', (e) => {
      if (e.key !== 'Tab') return;
      const f = [...c.querySelectorAll('a, button')], at = document.activeElement;
      if (e.shiftKey ? at === c || at === f[0] : at === f.at(-1)) { e.preventDefault(); close(true); }
    });
  }
  // Only the card closes: no other layer of the page hears this Esc.
  addEventListener('keydown', (e) => { if (e.key === 'Escape' && open) { e.stopPropagation(); close(true); } }, true);
  addEventListener('pointerdown', (e) => { if (open && e.target !== dim && !open.contains(e.target) && !card(open).contains(e.target)) close(); }, true);
  dim.addEventListener('click', () => close()); // on click, not on press, so the page behind never gets the tap
  addEventListener('scroll', () => { if (open) place(); }, { capture: true, passive: true });
  addEventListener('resize', () => { if (open) place(); });
})();
