// Ödeme günü 1–31 ve ay sonu (istemci): domain/util.js dueIn/dueIso sunucudaki public.due_in ile aynı kuralı izler; mülk sahibinin
// vade hesabı (logic.js dueDate) 31'i ertesi aya taşımaz; AVM biriminin günü sözleşmede yoksa kurumun günü; yeni metinlerin İngilizcesi var.
import { test, expect } from '@playwright/test';
import { buildSync } from 'esbuild';
import { mkdtempSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const D = new URL('../app/src/domain/', import.meta.url).pathname;
const STUBS = new URL('./stubs/', import.meta.url).pathname;
const src = (f) => readFileSync(new URL('../' + f, import.meta.url), 'utf8');
let M;

test.beforeAll(async () => {
  const out = join(mkdtempSync(join(tmpdir(), 'odeme-gunu-')), 'domain.mjs');
  buildSync({
    stdin: { contents: `export * from '${D}logic.js'; export * from '${D}util.js'; export * from '${D}importer.js';`, resolveDir: D, loader: 'js' },
    bundle: true, format: 'esm', platform: 'node', outfile: out, logLevel: 'silent',
    alias: { 'react-native': STUBS + 'react-native.js', '@react-native-async-storage/async-storage': STUBS + 'async-storage.js' }
  });
  M = await import(pathToFileURL(out).href);
});

test('dueIso: gün o ayda yoksa ayın son günü; artık yıl; 1–28 aynen', () => {
  expect(M.dueIso('2026-02', 30)).toBe('2026-02-28');
  expect(M.dueIso('2026-02', 31)).toBe('2026-02-28');
  expect(M.dueIso('2028-02', 29)).toBe('2028-02-29');
  expect(M.dueIso('2026-04', 31)).toBe('2026-04-30');
  expect(M.dueIso('2026-12', 31)).toBe('2026-12-31');
  expect(M.dueIso('2026-03', 5)).toBe('2026-03-05');
  expect(M.dueIso('2026-03', null)).toBe('2026-03-01');
  expect(M.iso(M.dueIn(2026, 12, 31))).toBe('2027-01-31');            // ay taşması (Aralık + 1) yeni yıla geçer
});

test('okDueDay: 1–31 tam sayı; boş, 0, 32 ve kesirli reddedilir', () => {
  for (const v of [1, '5', 28, 29, 30, 31, '31']) expect(M.okDueDay(v)).toBe(true);
  for (const v of ['', null, undefined, 0, 32, 2.5, 'a']) expect(M.okDueDay(v)).toBe(false);
});

test('mülk sahibi vadesi: ödeme günü 31 iken Nisan vadesi 30 Nisan (1 Mayıs değil), kira artışı vade gününe göre', () => {
  const p = { dueDay: 31, startDate: '2020-01-01', rent: 1000, rentHistory: [{ from: '2026-04-30', amount: 2000 }] };
  expect(M.iso(M.dueDate(p, '2026-04'))).toBe('2026-04-30');
  expect(M.iso(M.dueDate(p, '2026-02'))).toBe('2026-02-28');
  expect(M.iso(M.dueDate(p, '2026-05'))).toBe('2026-05-31');
  expect(M.rentAt(p, '2026-04')).toBe(2000);                          // 30 Nisan'daki artış Nisan kirasına girer
});

test('AVM birim günü: sözleşmedeki gün, yoksa kurumun kira günü; ortak gider birimin, yoksa kurumun (yeni ayarda), yoksa kira günü', () => {
  const auto = { rent_due_day: 31, due_day: 10 }, old = { due_day: 10 };
  expect(M.unitDueDay({}, 'kira', auto)).toBe(31);
  expect(M.unitDueDay({ due_day: 5 }, 'kira', auto)).toBe(5);
  expect(M.unitDueDay({ due_day: 5 }, 'ortak_gider', auto)).toBe(10);
  expect(M.unitDueDay({ due_day: 5, aidat_due_day: 15 }, 'ortak_gider', auto)).toBe(15);
  expect(M.unitDueDay({ due_day: 5 }, 'ciro', auto)).toBe(5);
  // Eski ayar (kurumun kira günü yok): ortak gider kira günüyle aynı; gün yoksa null (vade ay sonu).
  expect(M.unitDueDay({ due_day: 5 }, 'ortak_gider', old)).toBe(5);
  expect(M.unitDueDay({}, 'kira', old)).toBe(null);
  expect(M.unitDueDay({}, 'ortak_gider', null)).toBe(null);
});

test('Excel içe aktarma: ödeme günü 31 kabul, 32 reddedilir', () => {
  const rows = (day) => [M.COLUMNS.map((c) => c.header), M.COLUMNS.map((c) => (c.key === 'dueDay' ? String(day) : c.example || ''))];
  const msgs = (day) => JSON.stringify(M.validate(rows(day)));
  expect(msgs(31)).not.toMatch(/Ödeme günü 1 ile 31/);
  expect(msgs(32)).toMatch(/Ödeme günü 1 ile 31/);
});

test('ödeme günü ekranlarındaki her yeni metnin İngilizce karşılığı var', async () => {
  const { EN_PAKET } = await import('../app/src/domain/en-paket.js');
  const { EN_EXTRA } = await import('../app/src/domain/en-extra.js');
  const { EN_MULK } = await import('../app/src/domain/en-mulk.js');
  const { EN } = await import('../app/src/domain/en.js');
  const all = { ...EN_EXTRA, ...EN_MULK, ...EN_PAKET, ...EN };
  const keys = [...src('app/src/app-ui/due-day.tsx').matchAll(/\bt\('((?:[^'\\]|\\.)*)'/g)].map((m) => m[1]);
  for (const f of ['app/src/app-ui/site.tsx', 'app/src/app-ui/site-units.tsx', 'app/src/app-ui/sheets.tsx', 'app/src/app-ui/admin-property.tsx', 'app/src/domain/util.js']) {
    for (const m of src(f).matchAll(/\bt\('((?:[^'\\]|\\.)*)'/g)) if (/ödeme gün|Ödeme gün|ay sonu|ayın son|Ayın son|Vade:|Her ayın|ortak gider günü|Ortak gider günü|Kira: \{rent\}|son ödeme: \{due\}/.test(m[1])) keys.push(m[1]);
  }
  expect(keys.length).toBeGreaterThan(15);
  expect(keys.filter((k) => !(k in all))).toEqual([]);
});
