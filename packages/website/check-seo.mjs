#!/usr/bin/env node
// Verifies Switch website SEO/AEO invariants: JSON-LD validity, FAQPage 1:1 parity with visible HTML,
// canonical/OG/Twitter tags, sitemap.xml routes, robots.txt AI search crawlers, and llms.md structure.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const dir = path.join(path.dirname(fileURLToPath(import.meta.url)), 'public');
const origin = 'https://switch.samhq.app';

const pages = [
  { file: 'index.html', url: `${origin}/`, expectSoftware: true, expectFaq: true },
  { file: 'tools/index.html', url: `${origin}/tools/`, expectFaq: true },
  { file: 'guide/index.html', url: `${origin}/guide/`, expectFaq: true },
  { file: 'about/index.html', url: `${origin}/about/` },
  { file: 'privacy/index.html', url: `${origin}/privacy/` },
  { file: 'security/index.html', url: `${origin}/security/` },
  { file: 'terms/index.html', url: `${origin}/terms/` },
];

const decode = (s) => s
  .replace(/<[^>]+>/g, '')
  .replace(/&amp;/g, '&')
  .replace(/&lt;/g, '<')
  .replace(/&gt;/g, '>')
  .replace(/&quot;/g, '"')
  .replace(/&#39;/g, "'")
  .replace(/\s+/g, ' ')
  .trim();

function flattenGraph(data) {
  if (Array.isArray(data)) return data.flatMap(flattenGraph);
  if (data && Array.isArray(data['@graph'])) return data['@graph'].flatMap(flattenGraph);
  return data ? [data] : [];
}

for (const page of pages) {
  const full = path.join(dir, page.file);
  const html = fs.readFileSync(full, 'utf8');

  // Required meta tags
  assert.match(html, /<title>[^<]{10,}<\/title>/, `${page.file}: missing or too short <title>`);
  assert.match(html, /<meta name="description" content="[^"]{30,}">/, `${page.file}: missing description`);
  assert.match(html, /<meta name="robots" content="index,follow,max-image-preview:large">/, `${page.file}: missing robots meta`);
  assert.ok(html.includes(`<link rel="canonical" href="${page.url}">`), `${page.file}: canonical mismatch`);
  assert.ok(html.includes(`<meta property="og:url" content="${page.url}">`), `${page.file}: og:url mismatch`);
  assert.match(html, /<meta property="og:title" content="[^"]+">/, `${page.file}: missing og:title`);
  assert.match(html, /<meta property="og:description" content="[^"]+">/, `${page.file}: missing og:description`);
  assert.match(html, /<meta property="og:image" content="https:\/\/switch\.samhq\.app\/assets\/og\.jpg/, `${page.file}: missing og:image`);
  assert.match(html, /<meta name="twitter:card" content="summary_large_image">/, `${page.file}: missing twitter:card`);
  assert.match(html, /<meta name="twitter:title" content="[^"]+">/, `${page.file}: missing twitter:title`);
  assert.match(html, /<meta name="twitter:description" content="[^"]+">/, `${page.file}: missing twitter:description`);
  assert.match(html, /<meta name="twitter:image" content="https:\/\/switch\.samhq\.app\/assets\/og\.jpg/, `${page.file}: missing twitter:image`);
  assert.equal((html.match(/<h1\b/gi) || []).length, 1, `${page.file}: expected exactly one <h1>`);

  // Check every local relative href/src resolves on disk
  const pageDir = path.dirname(full);
  for (const m of html.matchAll(/\b(?:href|src)="([^"]+)"/gi)) {
    const raw = m[1];
    if (!raw || raw.startsWith('#') || raw.startsWith('http://') || raw.startsWith('https://') || raw.startsWith('mailto:')) continue;
    const clean = raw.split('#')[0].split('?')[0];
    if (!clean) continue;
    const target = clean.startsWith('/') ? path.join(dir, clean.slice(1)) : path.resolve(pageDir, clean);
    const resolved = clean.endsWith('/') ? path.join(target, 'index.html') : target;
    assert.ok(fs.existsSync(resolved), `${page.file}: broken local link/asset "${raw}" -> ${resolved}`);
  }

  // JSON-LD parsing & structure
  const scripts = [...html.matchAll(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/gi)];
  assert.ok(scripts.length >= 1, `${page.file}: missing JSON-LD`);
  const nodes = scripts.flatMap((m) => flattenGraph(JSON.parse(m[1])));

  if (page.expectSoftware) {
    const sw = nodes.find((n) => n['@type'] === 'SoftwareApplication');
    assert.ok(sw, `${page.file}: missing SoftwareApplication JSON-LD`);
    assert.equal(sw.name, 'Switch');
    assert.equal(sw.applicationCategory, 'DeveloperApplication');
    assert.match(sw.operatingSystem, /macOS/);
    assert.equal(sw.offers?.price, '0');
    assert.equal(sw.offers?.priceCurrency, 'USD');
    assert.match(sw.downloadUrl, /^https:\/\/github\.com\/samhqapp\/switch\/releases\/download\//);
    assert.ok(sw.softwareVersion, `${page.file}: missing softwareVersion`);
    assert.ok(sw.publisher, `${page.file}: missing publisher`);
    // Verify footer keeps MIT License anchor expected by deploy pipeline
    assert.ok(html.includes('<span>MIT License</span>'), `${page.file}: missing MIT License footer marker`);
  }

  if (page.expectFaq) {
    const faq = nodes.find((n) => n['@type'] === 'FAQPage');
    assert.ok(faq && Array.isArray(faq.mainEntity) && faq.mainEntity.length > 0, `${page.file}: missing FAQPage JSON-LD`);
    const visible = [...html.matchAll(/<details class="faq"[^>]*>\s*<summary>([\s\S]*?)<\/summary>\s*<p>([\s\S]*?)<\/p>\s*<\/details>/gi)]
      .map((m) => [decode(m[1]), decode(m[2])]);
    assert.equal(visible.length, faq.mainEntity.length, `${page.file}: visible FAQ count (${visible.length}) != JSON-LD count (${faq.mainEntity.length})`);
    faq.mainEntity.forEach((item, idx) => {
      assert.equal(item.name, visible[idx][0], `${page.file}: FAQ question #${idx + 1} mismatch`);
      assert.equal(item.acceptedAnswer?.text, visible[idx][1], `${page.file}: FAQ answer #${idx + 1} mismatch`);
    });
  }
}

// robots.txt check
const robots = fs.readFileSync(path.join(dir, 'robots.txt'), 'utf8');
for (const bot of ['OAI-SearchBot', 'PerplexityBot', 'Claude-SearchBot', 'Bingbot', 'Googlebot', '*']) {
  assert.ok(robots.includes(`User-agent: ${bot}`), `robots.txt missing ${bot}`);
}
assert.ok(robots.includes(`Sitemap: ${origin}/sitemap.xml`), 'robots.txt missing Sitemap');

// sitemap.xml check
const sitemap = fs.readFileSync(path.join(dir, 'sitemap.xml'), 'utf8');
const locs = [...sitemap.matchAll(/<loc>([^<]+)<\/loc>/g)].map((m) => m[1]);
assert.deepEqual(locs, pages.map((p) => p.url), 'sitemap.xml URLs must match all site pages');

// llms.md check
const llms = fs.readFileSync(path.join(dir, 'llms.md'), 'utf8');
for (const required of ['Claude Code', 'Codex CLI', 'Droid', 'Gemini CLI', 'brew install --cask samhqapp/tap/switch', 'DMG', 'macOS 14', 'MIT License', 'https://switch.samhq.app/tools/', 'https://switch.samhq.app/guide/']) {
  assert.ok(llms.includes(required), `llms.md missing "${required}"`);
}

console.log(`check-seo ok: ${pages.length} pages, JSON-LD + FAQ parity, robots.txt, sitemap.xml, and llms.md verified.`);
