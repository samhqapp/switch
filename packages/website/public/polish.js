// Off-screen pauses and the buttons of the comparison table.
(() => {
  const $ = (s, r = document) => r.querySelector(s), $$ = (s, r = document) => [...r.querySelectorAll(s)];

  // Loops made in CSS run only while they are on screen.
  $$('.k-marq, .wall-rows, .pan').forEach(el => new IntersectionObserver(es => el.classList.toggle('off', !es[es.length - 1].isIntersecting)).observe(el));

  // Comparison: the two buttons move by one column, and a soft edge shows while more columns wait.
  const cx = $('.cx'), s = $('.cx-s', cx), box = $('.cx-b'), [prev, next] = $$('button', box);
  const sync = () => { const max = s.scrollWidth - s.clientWidth; box.hidden = max < 2; prev.disabled = s.scrollLeft < 2; next.disabled = s.scrollLeft > max - 2; cx.classList.toggle('more', s.scrollLeft < max - 2); };
  box.addEventListener('click', e => { const b = e.target.closest('button'); if (b) s.scrollBy({ left: b.dataset.cx * s.querySelector('thead th:last-child').offsetWidth, behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth' }); });
  s.addEventListener('scroll', sync, { passive: true }); new ResizeObserver(sync).observe(s); sync();
})();
