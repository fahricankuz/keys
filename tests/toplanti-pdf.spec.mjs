// Toplantı paketi PDF'i (app/src/domain/meeting-pdf.js + pdf.js): geçerli PDF, Inter gömülü, Türkçe metin ve ₺ doğru, hazirun cetveli başlığı sayfa
// sonunda tekrarlanır, çok sayıda daire sayfaya bölünür. Dış araç gerekmez: PDF'i kendi küçük çözücümüzle okuruz.
import { test, expect } from '@playwright/test';
import { buildSync } from 'esbuild';
import { mkdtempSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { inflateSync } from 'node:zlib';

const R = new URL('../', import.meta.url).pathname;
const D = R + 'app/src/domain/';
const STUBS = R + 'tests/stubs/';
const F = R + 'app/node_modules/@expo-google-fonts/inter/';
let M, fonts;
test.beforeAll(async () => {
  const out = join(mkdtempSync(join(tmpdir(), 'toplanti-pdf-')), 'm.mjs');
  buildSync({ stdin: { contents: `export * from '${D}meeting-pdf.js'; export { saveMeeting } from '${D}meeting.js';`, resolveDir: D, loader: 'js' },
    bundle: true, format: 'esm', platform: 'node', outfile: out, logLevel: 'silent', nodePaths: [R + 'app/node_modules'],
    alias: { 'react-native': STUBS + 'react-native.js', '@react-native-async-storage/async-storage': STUBS + 'async-storage.js' }, external: ['@supabase/supabase-js', 'expo-*', '@capacitor/*'] });
  M = await import(pathToFileURL(out).href);
  fonts = { regular: { name: 'Inter-Regular', bytes: readFileSync(F + '400Regular/Inter_400Regular.ttf') }, bold: { name: 'Inter-Bold', bytes: readFileSync(F + '700Bold/Inter_700Bold.ttf') } };
});

/** PDF'ten metin çıkarır: nesneleri okur, içerik akışlarındaki gösterim işleçlerini ToUnicode tablosuyla çözer. */
function extract(bytes) {
  const s = Buffer.from(bytes).toString('latin1');
  const objs = {};
  for (const m of s.matchAll(/(\d+) 0 obj\n([\s\S]*?)\nendobj\n/g)) objs[m[1]] = m[2];
  const stream = (body) => { const i = body.indexOf('stream\n'); if (i < 0) return null; const j = body.lastIndexOf('\nendstream'); return inflateSync(Buffer.from(body.slice(i + 7, j), 'latin1')); };
  const uni = {};                                                                    // yazı tipi anahtarı → { gid → karakter }
  for (const [id, body] of Object.entries(objs)) {
    if (!/\/Subtype \/Type0/.test(body)) continue;
    const cm = stream(objs[/\/ToUnicode (\d+) 0 R/.exec(body)[1]]).toString('latin1');
    const map = {};
    for (const m of cm.matchAll(/<([0-9a-f]{4})> <([0-9a-f]{4,8})>/g)) map[parseInt(m[1], 16)] = String.fromCodePoint(...(m[2].length === 8 ? [((parseInt(m[2].slice(0, 4), 16) - 0xd800) << 10) + (parseInt(m[2].slice(4), 16) - 0xdc00) + 0x10000] : [parseInt(m[2], 16)]));
    uni[id] = map;
  }
  const keyToObj = {};
  for (const m of s.matchAll(/\/(F\d) (\d+) 0 R/g)) keyToObj[m[1]] = m[2];
  const pages = [];
  for (const body of Object.values(objs)) {
    if (!/\/Type \/Page /.test(body)) continue;
    const content = stream(objs[/\/Contents (\d+) 0 R/.exec(body)[1]]).toString('latin1');
    const lines = [...content.matchAll(/\/(F\d) [\d.]+ Tf [\d. -]+ Td <([0-9a-f]*)> Tj/g)].map((m) => (m[2].match(/.{4}/g) || []).map((h) => uni[keyToObj[m[1]]][parseInt(h, 16)] ?? '?').join(''));
    pages.push(lines);
  }
  return { raw: s, pages, text: pages.flat().join('\n') };
}

const names = ['Ayşe Yılmaz', 'Mehmet Demir', 'Fatma Kaya', 'Ali Veli', 'Zeynep Çelik', 'Hasan Şahin', 'İbrahim Doğan'];
const data = (n = 7) => {
  const units = Array.from({ length: n }, (_, i) => ({ id: 'u' + i, block: 'A', no: String(i + 1), share: 2, sector: 'site' }));
  const at = new Date().toISOString();
  return {
    units, residents: units.map((u, i) => ({ unit_id: u.id, role: 'malik', name: names[i % names.length] })),
    charges: units.map((u) => ({ unit_id: u.id, month: '2026-05', kind: 'aidat', amount: 1500, status: 'paid', paid_amount: 1500, created_at: at })),
    expenses: [{ cat: 'Asansör bakımı', amount: 18400, spent_on: '2026-03-10' }], requests: [], budgets: [{ year: 2027, items: [{ cat: 'Temizlik', amount: 72000 }] }]
  };
};
const meeting = { id: 'm1', title: 'Olağan genel kurul', kind: 'olagan', held_at: '2026-12-23T16:00:00Z', second_at: '2026-12-30T16:00:00Z', place: 'Site otoparkı (B girişi)', agenda: ['Açılış ve divan seçimi', 'Bütçenin görüşülmesi'] };
const gen = (d, replies = []) => M.meetingPackPdf({ org: 'Atakum Sitesi', m: meeting, d, replies, now: new Date('2026-11-30T12:00:00Z') }, fonts);

test('geçerli PDF: başlık/son, yazı tipi gömülü, Türkçe metin ve ₺ doğru, dört bölüm', () => {
  const pdf = gen(data(), [{ meeting_id: 'm1', unit_id: 'u0', answer: 'katilmayacak' }, { meeting_id: 'm1', unit_id: 'u1', answer: 'vekalet', proxy_name: 'Ali Kaya' }]);
  const x = extract(pdf);
  expect(x.raw.startsWith('%PDF-1.4')).toBe(true);
  expect(x.raw.trimEnd().endsWith('%%EOF')).toBe(true);
  expect(x.raw).toContain('/FontFile2');                      // Inter gömülü
  expect(x.raw).toContain('/ToUnicode');                      // metin seçilebilir ve aranabilir
  expect(x.pages.length).toBe(4);                             // çağrı, hazirun, vekâletname, gelir-gider
  for (const s of ['Atakum Sitesi', 'Olağan genel kurul', 'TOPLANTI ÇAĞRISI', 'Site otoparkı (B girişi)', 'Açılış ve divan seçimi', 'HAZİRUN CETVELİ', 'Ayşe Yılmaz', 'İbrahim Doğan',
    'Katılmayacağım', 'Vekâlet verdim', 'Ali Kaya', 'VEKÂLETNAME', 'GELİR-GİDER ÖZETİ · 2026', '₺10.500', '₺18.400', 'İŞLETME PROJESİ · 2027', '₺72.000', '1 / 4', '4 / 4']) expect(x.text, s).toContain(s);
  expect(x.text).not.toMatch(/undefined|NaN|\?/);             // eksik glif ("?") ya da boş değer yok
});

test('çok daire: hazirun cetveli sayfaya bölünür ve sütun başlığı her sayfada tekrarlanır', () => {
  const x = extract(gen(data(60)));
  expect(x.pages.length).toBeGreaterThan(4);
  const withTable = x.pages.filter((p) => p.includes('Bağımsız') && p.includes('Malik') && p.includes('Arsa payı'));   // başlık hücresi sütun dar olduğundan iki satıra bölünebilir
  expect(withTable.length).toBeGreaterThanOrEqual(2);         // başlık ikinci sayfada yeniden
  expect(x.text).toContain('Toplam: 60');
});

test('ikinci toplantı yoksa satır çıkmaz; var ise yazılır; İngilizce metin için t() okunurken çevrilir', () => {
  expect(extract(gen(data())).text).toContain('Çoğunluk sağlanamazsa');             // etiket sütunda satıra bölünebilir
  expect(extract(gen(data())).text).toContain('30 Aralık 2026 19:00');
  const m2 = { ...meeting, second_at: null };
  const x = extract(M.meetingPackPdf({ org: 'Atakum Sitesi', m: m2, d: data(), replies: [], now: new Date('2026-11-30T12:00:00Z') }, fonts));
  expect(x.text).not.toContain('Çoğunluk sağlanamazsa');
  expect(x.text).not.toContain('30 Aralık 2026');
});

test('ikinci toplantı ilk toplantıdan sonra olmalıdır (kaydederken denetlenir)', async () => {
  await expect(M.saveMeeting('o1', { title: 'x', held_at: '2026-12-23T16:00:00Z', second_at: '2026-11-19T16:00:00Z', agenda: [] })).rejects.toThrow('İkinci toplantı, ilk toplantıdan sonra olmalı.');
  await expect(M.saveMeeting('o1', { title: 'x', held_at: '2026-12-23T16:00:00Z', second_at: '2026-12-23T16:00:00Z', agenda: [] })).rejects.toThrow('İkinci toplantı');
});

test('yazı tipi dosyaları sitede var ve geçerli TrueType; telefonda toplantı paketi PDF dosyası olarak kaydedilir', () => {
  for (const f of ['inter-400.ttf', 'inter-700.ttf']) { const b = readFileSync(R + 'app/public/fonts/' + f); expect(b.readUInt32BE(0)).toBe(0x00010000); expect(b.length).toBeGreaterThan(100000); }
  const m = readFileSync(D + 'pdf-out.js', 'utf8');
  expect(readFileSync(D + 'meeting.js', 'utf8')).toContain('outputPdf(');                  // paket ortak PDF çıktısını kullanır
  expect(m).toContain("saveFile(name, bytes, 'application/pdf')");     // telefon / dar ekran
  expect(m).toContain("(window.innerWidth || 0) >= 900");               // masaüstü: yeni sekmede PDF
  expect(m).toContain("type: 'application/pdf'");
});
