// Doldurulan belge formları (app/src/domain/belge-form.js): alanlar, zorunlu alan kuralı, yeni kira önerisi ve sorumluluk uyarısı; belgenin PDF içeriği tests/belge-form-pdf.spec.mjs.
// Belge hukuki madde yazmaz.
import { test, expect } from '@playwright/test';
import { buildSync } from 'esbuild';
import { mkdtempSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const D = new URL('../app/src/domain/', import.meta.url).pathname;
const APP = new URL('../app/src/', import.meta.url).pathname;
const STUBS = new URL('./stubs/', import.meta.url).pathname;
let M, EN;
test.beforeAll(async () => {
  const dir = mkdtempSync(join(tmpdir(), 'belge-form-'));
  const out = join(dir, 'm.mjs');
  buildSync({
    stdin: { contents: `export * from '${D}belge-form.js';`, resolveDir: D, loader: 'js' },
    bundle: true, format: 'esm', platform: 'node', outfile: out, logLevel: 'silent',
    alias: { 'react-native': STUBS + 'react-native.js', '@react-native-async-storage/async-storage': STUBS + 'async-storage.js' },
    external: ['@supabase/supabase-js', 'expo-*', '@capacitor/*']
  });
  M = await import(pathToFileURL(out).href);
  EN = (await import(pathToFileURL(D + 'en-belge.js').href)).EN_BELGE;
});

const artis = { property: 'Kadıköy 2+1 · Moda Cd. 5', landlord: 'Ayşe Yılmaz', tenant: 'Mehmet Demir', rent: '20000', rate: '40', newRent: '28000', effective: '2026-12-01', method: 'Noter aracılığıyla', date: '2026-11-20', note: 'Kira 1 Aralık’tan itibaren geçerlidir.' };
const cagri = { org: 'Atakum Sitesi', kind: 'Olağan genel kurul', date: '2026-12-10', time: '19:00', place: 'Otopark B', agenda: 'Açılış\nBütçenin görüşülmesi', date2: '2026-12-17', time2: '19:00', method: 'Taahhütlü mektup', manager: 'Ali Kaya', sent: '2026-11-25' };
const karar = { org: 'Atakum Sitesi', kind: 'Olağan genel kurul', date: '2026-12-10', place: 'Otopark B', present: '30', total: '48', decisions: 'Bütçe kabul edildi\nYönetici seçildi', votes: '28 kabul, 2 ret', chair: 'Ali Kaya', clerk: 'Veli Can' };

test('uyarı: belgenin altına konan sorumluluk metni', () => {
  expect(M.disclaimer()).toContain('hukuki danışmanlık vermez');
});

test('zorunlu alanlar ve yeni kira önerisi (öneri yalnız ekranda; belgeye girilen tutar yazılır)', () => {
  expect(M.missingFields('artis', {})).toEqual(expect.arrayContaining(['property', 'landlord', 'tenant', 'rent', 'rate', 'newRent', 'effective', 'method', 'date']));
  expect(M.missingFields('artis', { ...artis })).toEqual([]);
  expect(M.missingFields('artis', { ...artis, tenant: '  ' })).toEqual(['tenant']);
  expect(M.missingFields('cagri', cagri)).toEqual([]);
  expect(M.missingFields('karar', { ...karar, decisions: '' })).toEqual(['decisions']);
  expect(M.suggestNewRent('20000', '40')).toBe(28000);
  expect(M.suggestNewRent('20000', '')).toBeNull();
  expect(M.rateFromRent('20000', '28000')).toBe(40);                    // yeni kiradan oran
  expect(M.rateFromRent('20000', '21000')).toBe(5);                     // yasal sınırın altı serbest
  expect(M.rateFromRent('20000', '')).toBeNull();
  expect(M.rateFromRent('0', '100')).toBeNull();
});

test('belge metninde hukuki madde, süre ya da yasal üst sınır yazmaz', () => {
  const src = readFileSync(D + 'belge-form.js', 'utf8');
  expect(src).not.toMatch(/madde\s*\d|Kat Mülkiyeti|TBK|Borçlar Kanunu|gün içinde|en geç \d|yasal üst sınır/i);
});

test('her metin İngilizce sözlükte; giriş noktaları yerinde (kira artışı ekranı, genel kurul kartı); telefonda da görünür', () => {
  const find = (f) => [...readFileSync(f, 'utf8').matchAll(/(?<![A-Za-z0-9_])t\('((?:[^'\\]|\\.)*)'/g)].map((m) => m[1].replace(/\\'/g, "'"));
  const keys = [...new Set([...find(D + 'belge-form.js'), ...find(D + 'belge-form-pdf.js'), ...find(APP + 'app-ui/belge-form.tsx')])];
  const missing = keys.filter((k) => !(k in EN));
  expect(missing, missing.join(' | ')).toEqual([]);
  expect(readFileSync(APP + 'app-ui/sheets.tsx', 'utf8')).toContain('<FormDocCard kind="artis"');
  const sm = readFileSync(APP + 'app-ui/site-meetings.tsx', 'utf8');
  expect(sm).toContain('<FormDocCard kind="cagri"'); expect(sm).toContain('<FormDocCard kind="karar"');
  expect(readFileSync(APP + 'app-ui/belge-form.tsx', 'utf8')).not.toContain("Platform.OS !== 'web'");   // telefonda da görünür; belge PDF olur
  expect(readFileSync(APP + 'domain/i18n.js', 'utf8')).toContain("import('./en-belge.js')");
});
