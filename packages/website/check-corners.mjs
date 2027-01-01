#!/usr/bin/env node
// Checks that a corner inside another corner follows it: inner radius = outer radius - gap, never under half of the
// outer radius, and back to the part's own radius (def) as the gap grows from one to two outer radii.
// Each row repeats the gap that the layout gives; change both together.
import assert from 'node:assert/strict';
import fs from 'node:fs';

const css = f => fs.readFileSync(new URL(`public/${f}`, import.meta.url), 'utf8').replace(/\/\*[\s\S]*?\*\//g, '');
const has = (f, text) => assert.ok(css(f).includes(text), `${f}: expected "${text}"`);

export function inner(outer, gap, def = 0) {
  const r = Math.max(outer - gap, outer / 2);
  const back = Math.min(1, Math.max(0, gap / outer - 1));
  return r + (def - r) * back;
}

assert.equal(inner(16, 6), 10);
assert.equal(inner(20, 18), 10);
assert.equal(inner(10, 15, 9), 7);
assert.equal(inner(10, 20, 9), 9);

const pairs = [
  ['download menu row', 'b.css', '.dm-i { display: flex; align-items: flex-start; gap: 12px; padding: 9px 10px; border-radius: 10px;', 16, 6, 10],
  ['phone menu row', 'b.css', '.mnp a { display: flex; align-items: center; height: 44px; padding: 0 12px; border-radius: 10px;', 16, 6, 10],
  ['download menu icon', 'b.css', 'width: 34px; height: 34px; margin-top: 1px; border-radius: 5px;', 10, 10, 5],
  ['download menu command', 'b.css', 'padding: 0 3px 0 8px; border-radius: 5px;', 10, 10, 5],
  ['download menu copy', 'b.css', '.dm-c .k-copy { flex: none; width: 20px; height: 20px; border-radius: 3px; }', 5, 3, 3],
  ['Homebrew copy', 'kit.css', '.brew .k-copy { flex: none; width: 22px; height: 22px; border-radius: 5px; }', 7, 2, 5],
  ['terminal copy', 'polish.css', '.cmd .k-copy { border-radius: 6px; }', 12, 6, 6],
  ['guide command', 'legal.css', '.lg-card pre { margin: auto 0 0; border-radius: 11px;', 22, 22, 11],
  ['home FAQ row', 'polish.css', '.faqs .faq summary { border-radius: 13px; }', 26, 16, 13],
  ['home FAQ row, phone', 'polish.css', '.faqs .faq summary { border-radius: 14px; }', 24, 10, 14],
  ['page FAQ row', 'legal.css', '.lg-faqs .faq summary { border-radius: 11px; }', 22, 14, 11],
  ['page FAQ row, phone', 'legal.css', '.lg-faqs .faq summary { border-radius: 16px; }', 22, 6, 16],
];
for (const [name, file, rule, outer, gap, radius] of pairs) {
  has(file, rule);
  assert.ok(rule.includes(`border-radius: ${radius}px`), `${name}: the rule and the radius differ`);
  // Half a pixel either way is rounding.
  assert.ok(Math.abs(inner(outer, gap, radius) - radius) <= 0.5, `${name}: ${radius}px, expected ${inner(outer, gap, radius)}px`);
}

console.log(`check-corners ok: ${pairs.length} corners follow their outer corner.`);
