// The page scroll bar, drawn here because the native one is hidden (sbar.css). A drag on the knob scrolls; a press above or below it jumps there.
(() => {
  const sbar = document.createElement('div'); sbar.className = 'sbar'; sbar.setAttribute('aria-hidden', 'true'); sbar.innerHTML = '<i></i>'; document.body.append(sbar);
  const knob = sbar.firstChild, root = document.documentElement; let kh = 0, near = false, drag = null, idle, tick = false;
  const place = () => { const H = root.scrollHeight, vh = innerHeight; sbar.hidden = H <= vh + 1; kh = Math.max(48, vh * vh / H); knob.style.height = `${kh}px`; knob.style.transform = `translate3d(0, ${scrollY / Math.max(1, H - vh) * (vh - kh)}px, 0)`; };
  const show = () => { sbar.classList.add('on'); clearTimeout(idle); if (!near && !drag) idle = setTimeout(() => sbar.classList.remove('on'), 1800); };
  const jump = (top) => scrollTo({ top, behavior: 'instant' }), per = () => (root.scrollHeight - innerHeight) / (innerHeight - kh);
  sbar.addEventListener('pointerenter', () => { near = true; show(); }); sbar.addEventListener('pointerleave', () => { near = false; show(); });
  sbar.addEventListener('pointerdown', (e) => { const t = knob.getBoundingClientRect().top; if (e.clientY < t || e.clientY > t + kh) jump((e.clientY - kh / 2) * per()); drag = { y: e.clientY, s: scrollY }; sbar.classList.add('drag'); sbar.setPointerCapture(e.pointerId); e.preventDefault(); });
  sbar.addEventListener('pointermove', (e) => drag && jump(drag.s + (e.clientY - drag.y) * per()));
  for (const end of ['pointerup', 'pointercancel']) sbar.addEventListener(end, () => { drag = null; sbar.classList.remove('drag'); show(); });
  addEventListener('scroll', () => { if (!tick) { tick = true; requestAnimationFrame(() => { tick = false; place(); }); } show(); }, { passive: true });
  addEventListener('resize', place); new ResizeObserver(place).observe(document.body); place();
})();
