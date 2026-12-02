// Yönetim kurulu raporu PDF'i (app/src/domain/site-report-pdf.js + pdf-out.js): geçerli PDF, Türkçe metin ve ₺ doğru; telefonda dosya olarak
// kaydedilir, masaüstünde yeni sekme açılır; PDF hazırlanamazsa HTML'e düşmez, açık bir hata gösterilir.
import { test, expect } from '@playwright/test';
import { buildSync } from 'esbuild';
import { mkdtempSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { extract } from './pdf-oku.mjs';

const R = new URL('../', import.meta.url).pathname;
const D = R + 'app/src/domain/';
const STUBS = R + 'tests/stubs/';
const F = R + 'app/node_modules/@expo-google-fonts/inter/';
let M, fonts;
test.beforeAll(async () => {
  const out = join(mkdtempSync(join(tmpdir(), 'rapor-pdf-')), 'm.mjs');
  buildSync({ stdin: { contents: `export * from '${D}site-report-pdf.js'; export { outputPdf } from '${D}pdf-out.js'; export { host } from '${D}host.js';`, resolveDir: D, loader: 'js' },
    bundle: true, format: 'esm', platform: 'node', outfile: out, logLevel: 'silent', nodePaths: [R + 'app/node_modules'],
    alias: { 'react-native': STUBS + 'react-native.js', '@react-native-async-storage/async-storage': STUBS + 'async-storage.js' }, external: ['@supabase/supabase-js', 'expo-*', '@capacitor/*'] });
  M = await import(pathToFileURL(out).href);
  fonts = { regular: { name: 'Inter-Regular', bytes: readFileSync(F + '400Regular/Inter_400Regular.ttf') }, bold: { name: 'Inter-Bold', bytes: readFileSync(F + '700Bold/Inter_700Bold.ttf') } };
});

const rapor = (extra = {}) => ({
  org: 'Atakum Sitesi', title: 'Kasım 2026 yönetim raporu', units: 12, now: new Date('2026-12-02T10:00:00Z'),
  cards: [{ label: 'İstenen', value: '₺36.000' }, { label: 'Tahsil edilen', value: '₺30.000' }, { label: 'Giderler', value: '₺12.500' }],
  charges: [['Aidat', '₺30.000', '₺36.000']], fxDiff: ['Kur farkı', '₺120'],
  expenses: [['Asansör', '₺9.000'], ['Temizlik', '₺3.500']],
  budget: { year: 2026, rows: [['Temizlik', '₺3.500', '₺6.000'], ['Asansör', '₺9.000', '₺5.000']] },
  debtors: [['A Blok No 3', '₺3.000']], requests: 'Talepler: 4 açıldı · 1 açık bekliyor', note: 'Tahsilat oranı %83', ...extra
});

test('rapor PDF: geçerli PDF, başlıklar ve Türkçe karakterli tutarlar okunur', () => {
  const bytes = M.siteReportPdf(rapor(), fonts);
  expect(Buffer.from(bytes).subarray(0, 5).toString()).toBe('%PDF-');
  const { text } = extract(bytes);
  for (const s of ['Atakum Sitesi', 'Kasım 2026 yönetim raporu', '₺36.000', 'Aidat', 'Kur farkı', 'Asansör', 'Temizlik', 'A Blok No 3', 'Talepler: 4 açıldı', 'Tahsilat oranı %83']) expect(text, s).toContain(s);
});

test('rapor PDF: borç ve kalem yoksa boş durum yazılır, çok kalem sayfaya bölünür', () => {
  const az = extract(M.siteReportPdf(rapor({ debtors: [], expenses: [], charges: [], budget: null, fxDiff: null }), fonts));
  expect(az.text).toContain('Gecikmiş borç yok.');
  const cok = extract(M.siteReportPdf(rapor({ expenses: Array.from({ length: 80 }, (_, i) => ['Kalem ' + i, '₺' + i]) }), fonts));
  expect(cok.pages.length).toBeGreaterThan(1);
});

test('çıktı: telefonda PDF dosyası olarak kaydedilir; PDF hazırlanamazsa dosya verilmez, açık hata gösterilir (HTML yedeği yok)', async () => {
  let saved = null, bildirim = null;
  M.host.saveFile = async (name, bytes, type) => { saved = { name, type, n: bytes.length }; return true; };
  M.host.notify = (x) => { bildirim = x; };
  expect(typeof document).toBe('undefined');                                       // telefon: pencere yok
  expect(await M.outputPdf('rapor.pdf', 'Rapor', async () => M.siteReportPdf(rapor(), fonts))).toBe(true);
  expect(saved).toMatchObject({ name: 'rapor.pdf', type: 'application/pdf' });
  saved = null;
  expect(await M.outputPdf('rapor.pdf', 'Rapor', async () => { throw new Error('yazı tipi alınamadı'); })).toBe(false);
  expect(saved).toBeNull();
  expect(bildirim.title).toBe('PDF hazırlanamadı');
});
