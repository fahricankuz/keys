// CRM şablonları: kitle seçimi, değişken doldurma, dosya bağlantıları ve dosya denetimi (app/src/domain/crm-sablon.js).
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

test('doldurma: ad ve kurum yerine konur; ad yoksa boşluk kalmaz; video ve sunum bağlantıları yerleşir', () => {
  const assets = [{ kind: 'video', title: 'Site tanıtımı', url: 'https://x/v.mp4' }, { kind: 'sunum', title: 'Site sunumu', url: 'https://x/s.pdf' }];
  const r = M.fillTemplate({ wa_text: 'Merhaba {ad}, {kurum} için\n\n{video}\n\n{sunum}', mail_subject: '{kurum} için', mail_body: 'Merhaba {ad},\n{video}' }, { name: 'Selin Yılmaz', company: 'Atakum Sitesi' }, assets);
  expect(r.wa).toBe('Merhaba Selin, Atakum Sitesi için\n\nSite tanıtımı: https://x/v.mp4\n\nSite sunumu: https://x/s.pdf');
  expect(r.subject).toBe('Atakum Sitesi için');
  expect(r.body).toBe('Merhaba Selin,\nSite tanıtımı: https://x/v.mp4\n\nSite sunumu: https://x/s.pdf');   // {sunum} yok: sonuna eklenir
  const e = M.fillTemplate({ wa_text: 'Merhaba {ad}, selam', mail_subject: 's', mail_body: 'b' }, { name: '' }, []);
  expect(e.wa).toBe('Merhaba, selam');
  expect(M.fillTemplate({ wa_text: 'x {kurum}', mail_subject: '', mail_body: '' }, {}, []).wa).toBe('x kurumunuz');
});

test('dosya yoksa {video} ve {sunum} boş kalır, metinde yer tutucu görünmez', () => {
  for (const [k, tp] of Object.entries(M.DEFAULTS)){
    const r = M.fillTemplate(tp, { name: 'Ali', company: 'Firma' }, []);
    for (const s of [r.wa, r.subject, r.body]) expect(s, k).not.toMatch(/[{}]/);
    expect(r.wa.length).toBeGreaterThan(40);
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

test('dosya denetimi: tür, 40 MB sınırı ve kitle başına 6 dosya', () => {
  expect(M.checkAsset({ name: 'a.mp4', size: 1000, mimeType: 'video/mp4' })).toBe(null);
  expect(M.checkAsset({ name: 'a.PDF', size: 1000 })).toBe(null);
  expect(M.checkAsset({ name: 'a.exe', size: 10 })).toMatch(/Yalnız/);
  expect(M.checkAsset({ name: 'a.mp4', size: 41 * 1024 * 1024 })).toMatch(/40/);
  expect(M.checkAsset({ name: 'a.mp4', size: 1 }, 6)).toMatch(/6/);
  expect(M.assetKind('video/mp4', 'x')).toBe('video');
  expect(M.assetKind('application/pdf', 'x.pdf')).toBe('sunum');
});
