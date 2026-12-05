// Dosya indirme / açma: veritabanı satırlarından ve RPC yanıtlarından gelen HAM depo yolu ("site-<kurum>/…", "<mülk>/…") ile
// "sb:" önekli değer aynı şekilde indirilir. Eskiden ham yol adres sanılıp reddediliyordu ("İndirilemedi"; site belgeleri, giderler,
// arşivdeki dekontlar). Telefonda toplantı paketi çökmez; web'de belge, satır içi betik olmadan açılır.
import { test, expect } from '@playwright/test';
import { buildSync } from 'esbuild';
import { mkdtempSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const D = new URL('../app/src/domain/', import.meta.url).pathname;
const STUBS = new URL('./stubs/', import.meta.url).pathname;
const dir = mkdtempSync(join(tmpdir(), 'indirme-'));
const alias = { 'react-native': STUBS + 'react-native.js', '@react-native-async-storage/async-storage': STUBS + 'async-storage.js', 'expo-secure-store': STUBS + 'expo-secure-store.js' };
let n = 0;
async function load(contents) {
  const out = join(dir, `m${n++}.mjs`);
  buildSync({ stdin: { contents, resolveDir: D, loader: 'js' }, bundle: true, format: 'esm', platform: 'node', outfile: out, logLevel: 'silent', alias, external: ['@supabase/supabase-js', 'expo-crypto'] });
  return import(pathToFileURL(out).href);
}

test('ham depo yolu "sb:" değerine çevrilir; adres, blob ve veri adresi olduğu gibi kalır', async () => {
  const B = await load(`export { asStored, downloadName } from '${D}backend.js';`);
  const site = 'site-3f2a9c1e-1111-2222-3333-444455556666/1732900000-sozlesme.pdf';
  expect(B.asStored(site)).toBe('sb:' + site);
  expect(B.asStored('p1/k_abc.webp')).toBe('sb:p1/k_abc.webp');
  expect(B.asStored('sb:' + site)).toBe('sb:' + site);                           // zaten önekli
  expect(B.asStored('https://x.supabase.co/a.pdf')).toBe('https://x.supabase.co/a.pdf');
  expect(B.asStored('blob:https://anahtar.io/abc')).toBe('blob:https://anahtar.io/abc');
  expect(B.asStored('data:image/png;base64,AAAA')).toBe('data:image/png;base64,AAAA');
  expect(B.asStored('javascript:alert(1)')).toBe('javascript:alert(1)');         // reddedilmeye devam eder (safeFileUrl)
  expect(B.asStored('')).toBe('');
  expect(B.asStored(null)).toBe(null);
  expect(B.downloadName(site, 'Kira sözleşmesi')).toBe('Kira sözleşmesi.pdf');   // uzantı depodaki yoldan
});

const PACK_ARGS = { org: 'Atakum Sitesi', m: { id: 'abcdef123456', title: 'Olağan genel kurul', kind: 'olagan', held_at: '2026-12-23T16:00:00Z', place: 'Ataköy', agenda: ['Açılış'] },
  d: { units: [{ id: 'u1', block: 'A', no: '1', share: 1, sector: 'site' }], residents: [], charges: [], expenses: [], requests: [], budgets: [] }, replies: [] };
const PUBLIC = new URL('../app/public/', import.meta.url).pathname;

test('toplantı paketi: telefonda pencere/blob yok → PDF dosyası olarak paylaşılır (yazı tipleri yerel dosyadan; ağdan bağımsız)', async () => {
  const M = await load(`export * from '${D}meeting.js'; export { host } from '${D}host.js';`);
  const realFetch = globalThis.fetch;
  globalThis.fetch = async (u) => { const p = '/' + String(u).split('anahtar.io/')[1]; const b = readFileSync(PUBLIC + p.slice(1)); return { ok: true, arrayBuffer: async () => b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength) }; };   // yazı tipleri ve logo yerel dosyadan
  try {
    let saved = null;
    M.host.saveFile = async (name, bytes, type) => { saved = { name, bytes, type }; return true; };
    expect(typeof document).toBe('undefined');                                    // telefon: document ve window.open yok
    expect(await M.openMeetingPack(PACK_ARGS)).toBe(true);
    expect(saved.name).toBe('toplanti-paketi-abcdef12.pdf');
    expect(saved.type).toBe('application/pdf');
    expect(new TextDecoder().decode(saved.bytes.slice(0, 5))).toBe('%PDF-');
    expect(Buffer.from(saved.bytes).toString('latin1')).toContain('/Subtype /Image');            // yüklenen gerçek logo gömülü
  } finally { globalThis.fetch = realFetch; }
});

test('toplantı paketi: PDF hazırlanamazsa (yazı tipi alınamadı) HTML verilmez; dosya kaydedilmez, açık hata gösterilir', async () => {
  const M = await load(`export * from '${D}meeting.js'; export { host } from '${D}host.js';`);
  const realFetch = globalThis.fetch;
  globalThis.fetch = async () => { throw new Error('ağ yok'); };
  try {
    let saved = null, bildirim = null;
    M.host.saveFile = async (name, bytes, type) => { saved = { name, bytes, type }; return true; };
    M.host.notify = (x) => { bildirim = x; };
    expect(await M.openMeetingPack(PACK_ARGS)).toBe(false);
    expect(saved).toBeNull();
    expect(bildirim.title).toBe('PDF hazırlanamadı');
  } finally { globalThis.fetch = realFetch; }
});

test('giriş noktaları: Dosya seç telefonda kamera ve galeri de sunar; belge listeleri ham yolla da indirir', () => {
  const f = readFileSync(new URL('../app/src/app-ui/forms.tsx', import.meta.url), 'utf8');
  expect(f).toContain("title={t('Kamerayla çek')}");
  expect(f).toContain("title={t('Galeriden seç')}");
  expect(f).toContain("(camera || kind === 'doc')");
  const b = readFileSync(D + 'backend.js', 'utf8');
  for (const fn of ['fileUrl', 'downloadFile', 'downloadName']) expect(b, fn).toMatch(new RegExp(`function ${fn}\\([^)]*\\)\\{\\n(?:.*\\n)?\\s+v = asStored\\(v\\);`));
});

test('telefon: indirilen dosya cihaza kaydedilir (paylaşım / Dosyalara kaydet); kaydedilemezse tarayıcı AÇILMAZ (Supabase adresi görünmesin), açık hata gösterilir', async () => {
  const B = await load(`export { downloadFile, openFile } from '${D}backend.js'; export { host } from '${D}host.js'; export { Platform } from 'react-native';`);
  B.Platform.OS = 'ios';
  const pdf = 'data:application/pdf;base64,JVBERi0xLjQK';
  const calls = [];
  B.host.notify = (x) => calls.push(['bildirim', x.title]);
  B.host.openUrl = (u) => calls.push(['tarayici', u]);
  // 1) Cihaza kaydedilir: ad ve adres paylaşım kancasına gider.
  B.host.saveUrl = async (u, name) => { calls.push(['kaydet', name]); return true; };
  expect(await B.downloadFile(pdf, 'Dekont Aralık')).toBe(true);
  expect(calls).toEqual([['kaydet', 'Dekont Aralık.pdf']]);
  // 1b) "Aç" da telefonda aynı yoldan gider (tarayıcı yok).
  calls.length = 0;
  expect(await B.openFile(pdf, 'Dekont')).toBe(true);
  expect(calls).toEqual([['kaydet', 'Dekont.pdf']]);
  // 2) Kaydedilemedi ya da kanca hata verdi: tarayıcı açılmaz, kullanıcıya hata gösterilir.
  for (const hook of [async () => false, async () => { throw new Error('indirilemedi'); }]) {
    calls.length = 0;
    B.host.saveUrl = hook;
    expect(await B.downloadFile(pdf, 'Dekont')).toBe(false);
    expect(calls).toEqual([['bildirim', 'İndirilemedi']]);
  }
  // 3) Güvenli olmayan adres hiçbir yere gitmez.
  calls.length = 0;
  expect(await B.downloadFile('javascript:alert(1)', 'x')).toBe(false);
  expect(calls).toEqual([['bildirim', 'İndirilemedi']]);
});

test('yükleme: HEIC/HEIF fotoğraf ".bin" değil gerçek uzantıyla saklanır', () => {
  const b = readFileSync(D + 'backend.js', 'utf8');
  expect(b).toContain("'image/heic':'heic'");
  expect(b).toContain("'image/heif':'heif'");
});

test('telefon: giriş tutanağı belge dosyası olarak paylaşılır; "Dekontu aç" telefonda window.open ya da tarayıcı kullanmaz', () => {
  const s = readFileSync(D + 'services.js', 'utf8');
  expect(s).toContain("'text/html'");
  expect(s).toMatch(/giris-tutanagi-/);
  const site = readFileSync(new URL('../app/src/app-ui/site.tsx', import.meta.url), 'utf8');
  expect(site).toContain("openFile('sb:' + x.receipt_path");                      // web: yeni sekme, telefon: cihaza indirilip açılır (window.open yok)
  expect(site).not.toMatch(/window\.open/);
});

test('telefon: talep videosu tarayıcıda açılmaz (sunucu adresi görünmesin); cihaza indirilip açılır, web sayfada oynatır', () => {
  const m = readFileSync(new URL('../app/src/app-ui/site-media.tsx', import.meta.url), 'utf8');
  expect(m).toContain("downloadFile(SB + path, t('Talep videosu'))");
  expect(m).not.toMatch(/Linking\.openURL/);
});

test('alt sayfa: Kapat sol üstte tek yerde; sayfaları yalnız kapatan alttaki bağımsız Kapat düğmeleri yok', () => {
  const o = readFileSync(new URL('../app/src/app-ui/overlays.tsx', import.meta.url), 'utf8');
  expect(o).toMatch(/position: 'absolute', top: 10, left: 14, height: 44, justifyContent: 'center' \}\}>\s*<PressScale onPress=\{close\}/);   // konum dış kapta (PressScale konumu iç katmana atar); ✕ ve "Kapat" yazısı
  expect(o).toContain("accessibilityLabel={t('Kapat')}");
  for (const f of ['store-purchase.tsx', 'sheets.tsx', 'legal.tsx']) {
    const s = readFileSync(new URL('../app/src/app-ui/' + f, import.meta.url), 'utf8');
    expect(s, f).not.toMatch(/title=\{t\('Kapat'\)\} onPress=\{close\}/);
  }
});
