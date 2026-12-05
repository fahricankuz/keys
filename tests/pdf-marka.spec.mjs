// Belgelerin marka kimliği (app/src/domain/pdf-brand.js + pdf.js): üst bantta gerçek logo PNG'si PDF'e gömülür (yazıyla çizilmiş taklit değil),
// başlıklar Inter Tight ExtraBold, ikinci sayfadan itibaren kurum ve belge adı sayfa başlığı olur; logo ya da başlık yazı tipi alınamazsa belge yine üretilir.
import { test, expect } from '@playwright/test';
import { buildSync } from 'esbuild';
import { mkdtempSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { extract, markaFonts } from './pdf-oku.mjs';

const R = new URL('../', import.meta.url).pathname;
const D = R + 'app/src/domain/';
const STUBS = R + 'tests/stubs/';
let M;
test.beforeAll(async () => {
  const out = join(mkdtempSync(join(tmpdir(), 'pdf-marka-')), 'm.mjs');
  buildSync({ stdin: { contents: `export * from '${D}pdf.js'; export * from '${D}pdf-brand.js'; export * from '${D}meeting-pdf.js'; export * from '${D}site-report-pdf.js'; export * from '${D}belge-form-pdf.js'; export { formDef } from '${D}belge-form.js';`, resolveDir: D, loader: 'js' },
    bundle: true, format: 'esm', platform: 'node', outfile: out, logLevel: 'silent', nodePaths: [R + 'app/node_modules'],
    alias: { 'react-native': STUBS + 'react-native.js', '@react-native-async-storage/async-storage': STUBS + 'async-storage.js' }, external: ['@supabase/supabase-js', 'expo-*', '@capacitor/*'] });
  M = await import(pathToFileURL(out).href);
});

const units = [1, 2, 3, 4].map((n) => ({ id: 'u' + n, block: 'A', no: String(n), share: 1, sector: 'site' }));
const pack = { org: 'Atakum Sitesi', m: { id: 'abcdef123456', title: 'Olağan genel kurul', kind: 'olagan', held_at: '2026-12-23T16:00:00Z', place: 'Ataköy', agenda: ['Açılış'] },
  d: { units, residents: [], charges: [], expenses: [], requests: [], budgets: [] }, replies: [], now: new Date('2026-12-05T10:00:00Z') };
const raw = (b) => Buffer.from(b).toString('latin1');

test('toplantı paketi: gerçek logo (2000×366 RGB PNG) gömülü, başlık Inter Tight, ikinci sayfadan itibaren sayfa başlığı', () => {
  const b = M.meetingPackPdf(pack, markaFonts());
  const s = raw(b);
  expect(s).toMatch(/\/Subtype \/Image \/Width 2000 \/Height 366 \/ColorSpace \/DeviceRGB/);
  expect(s).toContain('/Predictor 15');                                         // PNG akışı olduğu gibi gömülür
  expect(s).toContain('/BaseFont /InterTight-ExtraBold');
  expect(s).toMatch(/\/XObject << \/Im1 \d+ 0 R >>/);
  const { pages } = extract(b);
  expect(pages.length).toBeGreaterThan(1);
  expect(pages[0].join(' ')).not.toContain('Atakum Sitesi · Olağan genel kurul');          // ilk sayfada bant ve büyük başlık var, sayfa başlığı yok
  for (const p of pages.slice(1)) expect(p.join(' ')).toContain('Atakum Sitesi · Olağan genel kurul');
});

test('rapor ve üç belge de aynı marka bandını (logo) taşır', () => {
  const rapor = { org: 'Atakum Sitesi', title: 'Kasım 2026 yönetim raporu', units: 4, cards: [{ label: 'İstenen', value: '₺1' }], charges: [], fxDiff: null, expenses: [], budget: null, debtors: [], requests: 'Talepler' };
  expect(raw(M.siteReportPdf(rapor, markaFonts()))).toContain('/Subtype /Image');
  for (const kind of ['artis', 'cagri', 'karar']) {
    const v = Object.fromEntries(M.formDef(kind).fields.map((f) => [f.k, f.type === 'date' ? '2026-12-01' : 'x']));
    const s = raw(M.formDocPdf(kind, v, markaFonts(), new Date('2026-12-05T10:00:00Z')));
    expect(s, kind).toContain('/Subtype /Image');
    expect(s, kind).toContain('/BaseFont /InterTight-ExtraBold');
  }
});

test('logo ya da başlık yazı tipi yoksa belge yine üretilir (yazı wordmark\'ı, kalın Inter)', () => {
  const f = markaFonts(false); f.display = null;
  const b = M.meetingPackPdf(pack, f);
  expect(Buffer.from(b).subarray(0, 5).toString()).toBe('%PDF-');
  const s = raw(b);
  expect(s).not.toContain('/Subtype /Image');
  expect(extract(b).pages[0].join(' ')).toContain('anahtar');                    // yazı wordmark'ı
  // Bozuk logo baytları belgeyi düşürmez.
  const bad = markaFonts(); bad.logo = new Uint8Array([1, 2, 3]);
  expect(raw(M.meetingPackPdf(pack, bad))).not.toContain('/Subtype /Image');
});

test('PNG okuyucu: yalnız 8 bit RGB taramasız PNG; alfa kanallı ve bozuk dosya reddedilir', () => {
  const P = R + 'app/public/marka/';
  const logo = new Uint8Array(readFileSync(P + 'anahtar-logo-pdf.png'));
  const png = M.parsePng(logo);
  expect([png.w, png.h]).toEqual([2000, 366]);
  expect(png.data.length).toBeGreaterThan(10000);
  expect(() => M.parsePng(new Uint8Array(readFileSync(P + 'anahtar-logo-seffaf-beyaz.png')))).toThrow(/desteklenmiyor/);     // RGBA
  expect(() => M.parsePng(new Uint8Array([1, 2, 3, 4]))).toThrow();
});

test('marka dosyaları sitede var: Inter Tight ExtraBold TTF ve PDF logosu (bant rengiyle aynı zemin)', () => {
  const ttf = readFileSync(R + 'app/public/fonts/intertight-800.ttf');
  expect(ttf.readUInt32BE(0)).toBe(0x00010000);
  expect(ttf.length).toBeGreaterThan(100000);
  const l = readFileSync(R + 'app/public/marka/anahtar-logo-pdf.png');
  expect(l.subarray(1, 4).toString()).toBe('PNG');
  expect(M.C.ink).toBe('#1D1A19');                                                // logonun zemini (29, 26, 25) ile bant aynı renk
});
