(() => {
  const GH = 'https://github.com/samhqapp/switch';
  // The typed version is the fallback; the fetch at the end swaps in the live one from api.samhq.app.
  const zip = v => GH + `/releases/download/v${v}/Switch-v${v}-mac-arm64.zip`;
  const DL = zip('3.15.2');
  const base = document.body.dataset.base || '';
  const COLS = [
    ['Downloads', [['Download', DL], ['Install guide', base + 'guide/'], ['Homebrew', 'https://github.com/samhqapp/homebrew-tap/blob/main/Casks/switch.rb'], ['Release notes', GH + '/blob/master/docs/release-notes.md'], ['All releases', GH + '/releases']]],
    ['Project', [['Supported tools', base + 'tools/'], ['About', base + 'about/'], ['Forum', 'https://forum.samhq.app/'], ['Contact', 'mailto:support@samhq.app'], ['GitHub', GH], ['npm package', 'https://www.npmjs.com/package/@samhq/switch']]],
    ['Legal', [['Privacy', base + 'privacy/'], ['Terms', base + 'terms/'], ['Security', base + 'security/'], ['MIT License', GH + '/blob/master/LICENSE']]],
  ];
  const ext = u => u.startsWith('http') ? ' target="_blank" rel="noopener"' : '';
  document.querySelectorAll('[data-links]').forEach(el => { el.innerHTML = COLS.map(([h, ls]) => `<div><h4>${h}</h4>${ls.map(([t, u]) => `<a href="${u}"${ext(u)}>${t}</a>`).join('')}</div>`).join(''); });
  document.querySelectorAll('[data-gh]').forEach(a => { a.href = GH; });
  document.querySelectorAll('[data-notes]').forEach(a => { a.href = GH + '/releases/tag/v3.15.2'; });
  document.querySelectorAll('[data-gh-report]').forEach(a => { a.href = GH + '/security/advisories/new'; });

  // Release scripts update the releases manifest; this reads it, so a release needs no site edit.
  fetch('https://api.samhq.app/v1/releases').then(r => r.json()).then(j => {
    const v = j.switch.macos.version;
    if (!/^\d+\.\d+\.\d+$/.test(v)) return;
    document.querySelectorAll(`a[href="${DL}"]`).forEach(a => { a.href = zip(v); });
    document.querySelectorAll('[data-version]').forEach(el => { el.textContent = v; });
    document.querySelectorAll('[data-notes]').forEach(a => { a.href = GH + '/releases/tag/v' + v; });
    document.querySelectorAll('.dtoast b').forEach(b => { b.textContent = 'Downloading Switch ' + v; });
  }).catch(() => {});

  const dtoast = document.querySelector('.dtoast');
  let timer = 0;
  document.querySelectorAll('[data-dl]').forEach(a => {
    a.href = DL;
    a.addEventListener('click', () => {
      say('Downloading Switch ' + (document.querySelector('[data-version]')?.textContent || ''), 'Open it from Downloads, then move it to Applications.');
    });
  });

  function say(t, s) {
    if (!dtoast) return;
    dtoast.querySelector('b').textContent = t; dtoast.querySelector('div span').textContent = s;
    dtoast.classList.add('show'); clearTimeout(timer); timer = setTimeout(() => dtoast.classList.remove('show'), 4800);
  }

  // One dim layer for both menus. It takes the click that closes the menu, so the page behind never gets it.
  const dim = document.body.appendChild(document.createElement('div'));
  dim.className = 'mdim';

  const menu = document.querySelector('.dmenu');
  if (menu) {
    document.body.appendChild(menu);
    const items = [...menu.querySelectorAll('.dm-i')];
    let owner = null, scrollAt = 0;
    const close = refocus => {
      if (!owner) return;
      menu.classList.remove('on'); dim.classList.remove('on'); owner.setAttribute('aria-expanded', 'false');
      if (refocus) owner.focus();
      owner = null;
    };
    const open = (btn, first) => {
      if (owner === btn) return close();
      close(); owner = btn; btn.setAttribute('aria-expanded', 'true');
      const r = btn.closest('.dd').getBoundingClientRect(), w = menu.offsetWidth, W = document.documentElement.clientWidth;
      const left = Math.max(16, Math.min(r.left + r.width / 2 - w / 2, W - 16 - w));
      menu.style.left = left + scrollX + 'px'; menu.style.top = r.bottom + 8 + scrollY + 'px';
      menu.style.transformOrigin = `${r.right - 21 - left}px 0`;
      menu.classList.add('on'); dim.classList.remove('under'); dim.classList.add('on');
      scrollAt = scrollY;
      if (first) items[0].focus();
    };
    document.querySelectorAll('.dd-c').forEach(b => {
      b.addEventListener('click', e => open(b, e.detail === 0));
      b.addEventListener('keydown', e => { if (e.key === 'ArrowDown') { e.preventDefault(); open(b, true); } });
    });
    menu.addEventListener('click', e => {
      const it = e.target.closest('.dm-i');
      if (!it) return;
      if (it.dataset.copy) say('Command copied', 'Paste it in a terminal.');
      close(true);
    });
    menu.addEventListener('keydown', e => {
      const i = items.indexOf(document.activeElement), n = items.length;
      if (e.key === 'ArrowDown') items[(i + 1) % n].focus();
      else if (e.key === 'ArrowUp') items[(i - 1 + n) % n].focus();
      else if (e.key === 'Home') items[0].focus();
      else if (e.key === 'End') items[n - 1].focus();
      else if (e.key === 'Tab') return close();
      else if ((e.key === 'Enter' || e.key === ' ') && i >= 0) items[i].click();
      else return;
      e.preventDefault();
    });
    document.addEventListener('keydown', e => { if (e.key === 'Escape') close(true); });
    dim.addEventListener('click', () => close());
    document.addEventListener('pointerdown', e => { if (owner && e.target !== dim && !menu.contains(e.target) && !owner.contains(e.target)) close(); });
    addEventListener('scroll', () => { if (owner && Math.abs(scrollY - scrollAt) > 40) close(); }, { passive: true });
    addEventListener('resize', () => close());
  }

  const nav = document.querySelector('.nav');
  const tick = () => nav && nav.classList.toggle('scrolled', scrollY > 8);
  addEventListener('scroll', tick, { passive: true });
  tick();

  // Phone section menu: b.css hides the nav links at 900 px and below, so this button lists them instead.
  const navLinks = nav ? [...nav.querySelectorAll('nav a')] : [];
  if (navLinks.length) {
    const btn = document.createElement('button'), panel = document.createElement('div');
    btn.type = 'button'; btn.className = 'mnb'; btn.setAttribute('aria-label', 'Sections');
    btn.setAttribute('aria-expanded', 'false'); btn.setAttribute('aria-controls', 'mnp');
    btn.innerHTML = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="M2.5 4.5h11M2.5 8h11M2.5 11.5h11" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"/></svg>';
    panel.className = 'mnp'; panel.id = 'mnp';
    const copies = navLinks.map(a => panel.appendChild(a.cloneNode(true)));
    nav.querySelector('.wrap').append(btn, panel);
    const close = refocus => {
      if (!panel.classList.contains('on')) return;
      panel.classList.remove('on'); dim.classList.remove('on'); btn.setAttribute('aria-expanded', 'false');
      if (refocus) btn.focus();
    };
    btn.addEventListener('click', e => {
      if (panel.classList.contains('on')) return close();
      copies.forEach((c, i) => c.classList.toggle('on', navLinks[i].classList.contains('on')));
      panel.classList.add('on'); dim.classList.add('under', 'on'); btn.setAttribute('aria-expanded', 'true');
      if (e.detail === 0) copies[0].focus(); // opened by keyboard
    });
    panel.addEventListener('click', e => { if (e.target.closest('a')) close(); });
    document.addEventListener('keydown', e => { if (e.key === 'Escape') close(true); });
    dim.addEventListener('click', () => close());
    document.addEventListener('pointerdown', e => { if (e.target !== dim && !panel.contains(e.target) && !btn.contains(e.target)) close(); });
    addEventListener('resize', () => close());
  }
})();
