// Doldurulan belge formları PDF'i (app/src/domain/belge-form-pdf.js): geçerli PDF; girilen bilgiler, tutarlar, numaralı gündem ve kararlar, imza alanları ve
// sorumluluk uyarısı; ikinci toplantı yalnız girilince; Türkçe karakterler doğru. Telefonda dosya olarak kaydedilir (pdf-out.js).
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
  const out = join(mkdtempSync(join(tmpdir(), 'belge-pdf-')), 'm.mjs');
  buildSync({ stdin: { contents: `export * from '${D}belge-form-pdf.js'; export { disclaimer, FORM_KINDS, formDef } from '${D}belge-form.js';`, resolveDir: D, loader: 'js' },
    bundle: true, format: 'esm', platform: 'node', outfile: out, logLevel: 'silent', nodePaths: [R + 'app/node_modules'],
    alias: { 'react-native': STUBS + 'react-native.js', '@react-native-async-storage/async-storage': STUBS + 'async-storage.js' }, external: ['@supabase/supabase-js', 'expo-*', '@capacitor/*'] });
  M = await import(pathToFileURL(out).href);
  fonts = { regular: { name: 'Inter-Regular', bytes: readFileSync(F + '400Regular/Inter_400Regular.ttf') }, bold: { name: 'Inter-Bold', bytes: readFileSync(F + '700Bold/Inter_700Bold.ttf') } };
});

const NOW = new Date('2026-12-02T10:00:00Z');
const artis = { property: 'Kadıköy 2+1 · Moda Cd. 5', landlord: 'Ayşe Yılmaz', tenant: 'Mehmet Demir', rent: '20000', rate: '40', newRent: '28000', effective: '2026-12-01', method: 'Noter aracılığıyla', date: '2026-11-20', note: 'Görüşme sonrası yazılı bildirim.' };
const cagri = { org: 'Atakum Sitesi', kind: 'Olağan genel kurul', date: '2026-12-10', time: '19:00', place: 'Otopark B', agenda: 'Açılış\nBütçenin görüşülmesi', date2: '2026-12-17', time2: '19:30', method: 'Taahhütlü mektup', manager: 'Ali Veli', sent: '2026-11-25' };
const karar = { org: 'Atakum Sitesi', kind: 'Olağan genel kurul', date: '2026-12-10', place: 'Otopark B', present: '30', total: '48', decisions: 'Bütçe kabul edildi\nYönetici seçildi', votes: '28 kabul, 2 ret', chair: 'Zeynep Kaya', clerk: 'Can Öz' };
const oku = (kind, v) => { const b = M.formDocPdf(kind, v, fonts, NOW); expect(Buffer.from(b).subarray(0, 5).toString()).toBe('%PDF-'); const r = extract(b); return { ...r, text: r.text.replace(/\n/g, ' ') }; };

test('kira artış bildirimi: girilen bilgiler, tutarlar, imza alanları ve uyarı', () => {
  const { text, pages } = oku('artis', artis);
  expect(pages.length).toBe(1);
  for (const s of ['Kira bedeli artış bildirimi', 'Ayşe Yılmaz', 'Mehmet Demir', 'Kadıköy 2+1', '₺20.000', '₺28.000', '%40', '1 Aralık 2026', 'Noter aracılığıyla', '20 Kasım 2026', 'Görüşme sonrası', 'BİLDİRİMİ YAPAN', 'TEBELLÜĞ EDEN', 'İmza', 'hukuki danışmanlık vermez']) expect(text, s).toContain(s);
});

test('çağrı mektubu: numaralı gündem, ikinci toplantı yalnız girilince', () => {
  const t1 = oku('cagri', cagri).text;
  for (const s of ['Genel kurul çağrı mektubu', 'Atakum Sitesi', '10 Aralık 2026', '19:00', 'Otopark B', '1.', 'Açılış', '2.', 'Bütçenin görüşülmesi', 'İkinci toplantı', '17 Aralık 2026', 'Ali Veli', 'hukuki danışmanlık vermez']) expect(t1, s).toContain(s);
  expect(oku('cagri', { ...cagri, date2: '', time2: '' }).text).not.toContain('İkinci toplantı');
});

test('karar defteri: kararlar numaralı, katılım ve oylama, başkan ve katip imzası', () => {
  const t1 = oku('karar', karar).text;
  for (const s of ['Karar defteri sayfası', 'Bütçe kabul edildi', 'Yönetici seçildi', '30 / 48', '28 kabul, 2 ret', 'Zeynep Kaya', 'Can Öz', 'TOPLANTI BAŞKANI', 'KATİP', 'hukuki danışmanlık vermez']) expect(t1, s).toContain(s);
});

test('uzun ve zararlı girdi belgeyi bozmaz: çok kalem sayfaya bölünür, özel karakterler düz metin olarak yazılır', () => {
  const uzun = Array.from({ length: 70 }, (_, i) => 'Karar ' + (i + 1) + ' <b>x</b> & "tırnak"').join('\n');
  const { pages, text } = oku('karar', { ...karar, decisions: uzun });
  expect(pages.length).toBeGreaterThan(1);
  expect(text).toContain('<b>x</b> & "tırnak"');
  for (const kind of M.FORM_KINDS) expect(() => oku(kind, Object.fromEntries(M.formDef(kind).fields.map((f) => [f.k, f.type === 'date' ? '2026-12-01' : '<script>x</script>'])))).not.toThrow();
});
