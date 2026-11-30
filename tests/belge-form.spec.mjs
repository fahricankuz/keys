// Doldurulan belge formları (app/src/domain/belge-form.js): kira artış bildirimi, genel kurul çağrı mektubu, karar defteri sayfası.
// Belge kullanıcının girdiği bilgileri koyar, hukuki madde yazmaz, sorumluluk uyarısını taşır, betik içermez; bilgiler kaçışlanır.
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

test('kira artış bildirimi: girilen bilgiler, tutarlar ve imza alanları; uyarı belgenin altında', () => {
  const h = M.formDocHtml('artis', artis);
  for (const s of ['Kira bedeli artış bildirimi', 'Ayşe Yılmaz', 'Mehmet Demir', 'Kadıköy 2+1', '₺20.000', '₺28.000', '%40', '1 Aralık 2026', 'Noter aracılığıyla', '20 Kasım 2026', 'Kira 1 Aralık’tan itibaren geçerlidir.', 'Tebellüğ eden', 'Bildirimi yapan']) expect(h, s).toContain(s);
  expect(h).toContain(M.disclaimer());
  expect(M.disclaimer()).toContain('hukuki danışmanlık vermez');
});

test('çağrı mektubu ve karar defteri: bilgiler, numaralı gündem ve kararlar, ikinci toplantı yalnız girilince', () => {
  const c = M.formDocHtml('cagri', cagri);
  for (const s of ['Genel kurul çağrı mektubu', 'Atakum Sitesi', '10 Aralık 2026', '19:00', 'Otopark B', '<li>Açılış</li>', '<li>Bütçenin görüşülmesi</li>', 'İkinci toplantı', '17 Aralık 2026', 'Ali Kaya']) expect(c, s).toContain(s);
  expect(M.formDocHtml('cagri', { ...cagri, date2: '', time2: '' })).not.toContain('İkinci toplantı');
  const k = M.formDocHtml('karar', karar);
  for (const s of ['Karar defteri sayfası', '<td class="no">1</td><td>Bütçe kabul edildi</td>', '<td class="no">2</td><td>Yönetici seçildi</td>', '30 / 48', '28 kabul, 2 ret', 'Toplantı başkanı', 'Katip', 'Veli Can']) expect(k, s).toContain(s);
  expect(k).toContain(M.disclaimer());
});

test('güvenlik: bilgiler kaçışlanır, belgede betik ve olay özniteliği yok, yabancı kaynak adresi girmez', () => {
  const evil = '<img src=x onerror=alert(1)><script>x</script>"\'&';
  for (const kind of M.FORM_KINDS) {
    const vals = Object.fromEntries(M.formDef(kind).fields.map((f) => [f.k, f.type === 'date' ? '2026-12-01' : evil]));
    const h = M.formDocHtml(kind, vals, { origin: 'javascript:alert(1)' });
    expect(h, kind).not.toMatch(/<script\b/i);
    expect(h, kind).not.toMatch(/<img src=x/i);
    expect(h, kind).not.toMatch(/<[^>]*\son[a-z]+\s*=/i);   // etiketin içinde olay özniteliği yok (kaçışlanmış metin sayılmaz)
    expect(h, kind).toContain('&lt;script&gt;');
    expect(h, kind).not.toContain('javascript:');
  }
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
  expect(M.formDocHtml('artis', { ...artis, newRent: '27000' })).toContain('₺27.000');   // kullanıcının değeri, öneri değil
});

test('belge metninde hukuki madde, süre ya da yasal üst sınır yazmaz', () => {
  const src = readFileSync(D + 'belge-form.js', 'utf8');
  expect(src).not.toMatch(/madde\s*\d|Kat Mülkiyeti|TBK|Borçlar Kanunu|gün içinde|en geç \d|yasal üst sınır/i);
});

test('her metin İngilizce sözlükte; giriş noktaları yerinde (kira artışı ekranı, genel kurul kartı); telefonda görünmez', () => {
  const find = (f) => [...readFileSync(f, 'utf8').matchAll(/(?<![A-Za-z0-9_])t\('((?:[^'\\]|\\.)*)'/g)].map((m) => m[1].replace(/\\'/g, "'"));
  const keys = [...new Set([...find(D + 'belge-form.js'), ...find(APP + 'app-ui/belge-form.tsx')])];
  const missing = keys.filter((k) => !(k in EN));
  expect(missing, missing.join(' | ')).toEqual([]);
  expect(readFileSync(APP + 'app-ui/sheets.tsx', 'utf8')).toContain('<FormDocCard kind="artis"');
  const sm = readFileSync(APP + 'app-ui/site-meetings.tsx', 'utf8');
  expect(sm).toContain('<FormDocCard kind="cagri"'); expect(sm).toContain('<FormDocCard kind="karar"');
  expect(readFileSync(APP + 'app-ui/belge-form.tsx', 'utf8')).toContain("Platform.OS !== 'web'");
  expect(readFileSync(APP + 'domain/i18n.js', 'utf8')).toContain("import('./en-belge.js')");
});
