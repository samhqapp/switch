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

  // One dim layer for both menus and the report cards. It takes the click that closes them, so the page behind never gets it.
  const dim = document.body.appendChild(document.createElement('div'));
  dim.className = 'mdim';

  // One menu is open at a time. A closed menu is inert, also while it fades out.
  let cur = null;
  // A closed menu gives up its place: there it could make a smaller page wider or longer.
  const park = box => { if (cur?.box !== box) box.style.left = box.style.top = ''; };
  const closeMenu = refocus => {
    if (!cur) return;
    const { box, btn } = cur;
    cur = null;
    box.classList.remove('on'); dim.classList.remove('on'); btn.setAttribute('aria-expanded', 'false');
    if (refocus) btn.focus();
    box.inert = true;
    clearTimeout(box.parkTimer); // a quick second close starts its own fade
    box.parkTimer = setTimeout(() => park(box), 200); // after the fade
  };
  const openMenu = (box, btn, under) => {
    closeMenu(); cur = { box, btn };
    box.inert = false; box.classList.add('on'); btn.setAttribute('aria-expanded', 'true');
    dim.classList.toggle('under', under); dim.classList.add('on');
  };
  const leave = e => { if (cur && e.target !== dim && !cur.box.contains(e.target) && !cur.btn.contains(e.target)) closeMenu(); };
  document.addEventListener('pointerdown', leave);
  document.addEventListener('focusin', leave);
  document.addEventListener('keydown', e => { if (e.key === 'Escape') closeMenu(true); });
  dim.addEventListener('click', () => closeMenu());
  addEventListener('resize', () => closeMenu());

  const menu = document.querySelector('.dmenu');
  if (menu) {
    document.body.appendChild(menu);
    menu.inert = true;
    const items = [...menu.querySelectorAll('.dm-i')];
    let scrollAt = 0;
    const open = (btn, first) => {
      if (cur?.btn === btn) return closeMenu();
      const r = btn.closest('.dd').getBoundingClientRect(), w = menu.offsetWidth, W = document.documentElement.clientWidth;
      const left = Math.max(16, Math.min(r.left + r.width / 2 - w / 2, W - 16 - w));
      menu.style.left = left + scrollX + 'px'; menu.style.top = r.bottom + 8 + scrollY + 'px';
      menu.style.transformOrigin = `${r.right - 21 - left}px 0`;
      openMenu(menu, btn, false);
      scrollAt = scrollY;
      if (first) items[0].focus();
    };
    document.querySelectorAll('.dd-c').forEach(b => {
      b.addEventListener('click', e => open(b, e.detail === 0));
      b.addEventListener('keydown', e => { if (e.key === 'ArrowDown') { e.preventDefault(); if (cur?.btn === b) items[0].focus(); else open(b, true); } });
    });
    menu.addEventListener('click', e => {
      const it = e.target.closest('.dm-i');
      if (!it) return;
      if (it.dataset.copy) say('Command copied', 'Paste it in a terminal.');
      closeMenu(true);
    });
    menu.addEventListener('keydown', e => {
      const i = items.indexOf(document.activeElement), n = items.length;
      if (e.key === 'ArrowDown') items[(i + 1) % n].focus();
      else if (e.key === 'ArrowUp') items[(i - 1 + n) % n].focus();
      else if (e.key === 'Home') items[0].focus();
      else if (e.key === 'End') items[n - 1].focus();
      else if (e.key === 'Tab') return closeMenu(true); // Tab then goes on from the button
      else if ((e.key === 'Enter' || e.key === ' ') && i >= 0) items[i].click();
      else return;
      e.preventDefault();
    });
    addEventListener('scroll', () => { if (cur?.box === menu && Math.abs(scrollY - scrollAt) > 40) closeMenu(); }, { passive: true });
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
    panel.inert = true;
    btn.addEventListener('click', e => {
      if (cur?.box === panel) return closeMenu();
      copies.forEach((c, i) => c.classList.toggle('on', navLinks[i].classList.contains('on')));
      openMenu(panel, btn, true);
      if (e.detail === 0) copies[0].focus(); // opened by keyboard
    });
    panel.addEventListener('click', e => { if (e.target.closest('a')) closeMenu(); });
  }
})();
