// CRM şablonları: kitle seçimi, değişken doldurma, sayfa bağlantıları (app/src/domain/crm-sablon.js).
import { test, expect } from '@playwright/test';
import { build } from 'esbuild';
import { mkdtempSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const D = new URL('../app/src/domain/', import.meta.url).pathname;
const STUBS = new URL('./stubs/', import.meta.url).pathname;
let M;
test.beforeAll(async () => {
  const out = join(mkdtempSync(join(tmpdir(), 'crm-sablon-')), 'm.mjs');
  await build({
    stdin: { contents: `export * from '${D}crm-sablon.js';`, resolveDir: D, loader: 'js' }, bundle: true, format: 'esm', platform: 'node', outfile: out, logLevel: 'silent',
    alias: { 'react-native': STUBS + 'react-native.js', '@react-native-async-storage/async-storage': STUBS + 'async-storage.js', 'expo-secure-store': STUBS + 'expo-secure-store.js' },
    external: ['@supabase/supabase-js', 'expo-crypto']
  });
  M = await import(pathToFileURL(out).href);
});

test('kitle: sektör varsa sektör, bireysel pakette bireysel, yoksa genel', () => {
  expect(M.segmentOf({ sector: 'site', plan: 'kurumsal' })).toBe('site');
  expect(M.segmentOf({ sector: 'avm' })).toBe('avm');
  expect(M.segmentOf({ plan: 'bes' })).toBe('bireysel');
  expect(M.segmentOf({ plan: 'tek', sector: '' })).toBe('bireysel');
  expect(M.segmentOf({ plan: 'kurumsal' })).toBe('genel');
  expect(M.segmentOf(null)).toBe('genel');
  expect(Object.keys(M.DEFAULTS).sort()).toEqual([...M.SEGMENT_KEYS].sort());
});

test('doldurma: ad ve kurum yerine konur; ad yoksa boşluk kalmaz; {sayfa} kitlenin anahtar.io sayfası olur', () => {
  const r = M.fillTemplate({ wa_text: 'Merhaba {ad}, {kurum} için\n\n{sayfa}', mail_subject: '{kurum} için', mail_body: 'Merhaba {ad},\n{sayfa}' }, { name: 'Selin Yılmaz', company: 'Atakum Sitesi' }, 'site');
  expect(r.wa).toBe('Merhaba Selin, Atakum Sitesi için\n\nhttps://anahtar.io/cozumler/site-yonetimi/#video');
  expect(r.subject).toBe('Atakum Sitesi için');
  expect(r.body).toBe('Merhaba Selin,\nhttps://anahtar.io/cozumler/site-yonetimi/#video');
  const e = M.fillTemplate({ wa_text: 'Merhaba {ad}, selam', mail_subject: 's', mail_body: 'b' }, { name: '' });
  expect(e.wa).toBe('Merhaba, selam');
  expect(M.fillTemplate({ wa_text: 'x {kurum}', mail_subject: '', mail_body: '' }, {}).wa).toBe('x kurumunuz');
  // eski metinler: {video} sayfa bağlantısıdır, {sunum} boş kalır
  expect(M.fillTemplate({ wa_text: 'a {video}\n\n{sunum}', mail_subject: '', mail_body: '' }, {}, 'genel').wa).toBe('a https://anahtar.io/destek/#videolar');
});

test('sayfa bağlantıları: her kitlenin sayfası var; video yoksa metin videodan söz etmez', () => {
  expect(Object.keys(M.PAGES).sort()).toEqual([...M.SEGMENT_KEYS].sort());
  expect(M.pageFor('bireysel').url).toBe('https://anahtar.io/cozumler/mulk-sahibi/#video');
  expect(M.pageFor('bilinmeyen').url).toBe('https://anahtar.io/destek/#videolar');
  for (const [k, tp] of Object.entries(M.DEFAULTS)){
    const r = M.fillTemplate(tp, { name: 'Ali', company: 'Firma' }, k);
    for (const s of [r.wa, r.subject, r.body]) expect(s, k).not.toMatch(/[{}]/);
    expect(r.wa, k).toContain(M.pageFor(k).url);
    expect(r.body, k).toContain(M.pageFor(k).url);
    if (!M.pageFor(k).video) expect(r.wa + r.body, k).not.toMatch(/video/i);
  }
});

test('yerleşik metinler: uzunluk sınırları içinde, düşünce çizgisi yok', () => {
  for (const [k, tp] of Object.entries(M.DEFAULTS)){
    expect(tp.wa_text.length, k).toBeLessThanOrEqual(2000);
    expect(tp.mail_subject.length, k).toBeLessThanOrEqual(200);
    expect(tp.mail_body.length, k).toBeLessThanOrEqual(6000);
    expect(tp.wa_text + tp.mail_subject + tp.mail_body, k).not.toMatch(/—/);
  }
});

test('şablon seçimi: kayıt varsa kayıt, yoksa yerleşik', () => {
  const rec = { site: { wa_text: 'W', mail_subject: 'S', mail_body: 'B' } };
  expect(M.templateFor(rec, 'site')).toEqual({ wa_text: 'W', mail_subject: 'S', mail_body: 'B' });
  expect(M.templateFor(rec, 'avm')).toEqual(M.DEFAULTS.avm);
  expect(M.templateFor({}, 'bilinmeyen')).toEqual(M.DEFAULTS.genel);
});
