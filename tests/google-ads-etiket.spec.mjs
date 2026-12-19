// Google Ads dönüşüm etiketi (yalnız web sitesi): çerez onayı olmadan Google'a hiçbir istek gitmez; etiket yalnız tanıtım ve kayıt sayfalarına eklenir
// (panel, yönetici ve giriş sayfalarına eklenmez); CSP yalnız o sayfalarda genişler; kayıt tamamlanınca dönüşüm yalnız onayla gönderilir;
// gizlilik politikası yeni duruma göre güncellenmiştir. Mobil uygulama etkilenmez (uygulama kodu window.anahtarCerez'i yalnız web'de bulur).
import { test, expect } from '@playwright/test';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const root = (p) => new URL('../' + p, import.meta.url).pathname;
const read = (p) => readFileSync(root(p), 'utf8');
const CEREZ = read('app/public/cerez.js');
const SITE = 'http://anahtar.test';

// ---------- build: sayfa seçimi ve CSP ----------
function build() {
  const d = mkdtempSync(join(tmpdir(), 'anahtar-ads-'));
  const page = () => '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"/></head><body><script>window.__a=1</script></body></html>';
  for (const f of ['index', 'giris', 'uygulama', 'gizlilik', 'admin', 'dogrula', 'kayit/mulk-sahibi', 'blog/yazi', 'cozumler/site-yonetimi', 'kira-artis-hesaplama', 'belge', 'katil']) {
    mkdirSync(join(d, f.split('/').slice(0, -1).join('/') || '.'), { recursive: true });
    writeFileSync(join(d, f + '.html'), page());
  }
  execFileSync('node', [root('app/scripts/harden-html.mjs'), d], { env: { ...process.env, EXPO_PUBLIC_SUPABASE_URL: 'https://abcd.supabase.co', EXPO_PUBLIC_TURNSTILE_SITE_KEY: '', EXPO_PUBLIC_SENTRY_DSN_WEB: '', EXPO_BASE_URL: '' }, encoding: 'utf8' });
  return d;
}
const cspOf = (html) => Object.fromEntries(html.match(/http-equiv="Content-Security-Policy" content="([^"]+)"/)[1].split('; ').map((x) => [x.split(' ')[0], x.split(' ').slice(1)]));

test('etiket yalnız tanıtım, yasal ve kayıt sayfalarına eklenir; panel, yönetici, giriş, davet ve belge sayfalarına eklenmez', () => {
  const d = build();
  for (const f of ['index', 'gizlilik', 'kayit/mulk-sahibi', 'blog/yazi', 'cozumler/site-yonetimi', 'kira-artis-hesaplama']) expect(readFileSync(join(d, f + '.html'), 'utf8'), f).toContain('<script src="/cerez.js" defer></script>');
  for (const f of ['giris', 'uygulama', 'admin', 'dogrula', 'belge', 'katil']) {
    const h = readFileSync(join(d, f + '.html'), 'utf8');
    expect(h, f).not.toContain('cerez.js');
    expect(h, f).not.toMatch(/google|doubleclick/i);                       // CSP'ye de Google girmez
  }
});

test('CSP: Google adresleri yalnız etiketli sayfalarda; betik için satır içi izin (unsafe-inline) hiçbir zaman yok', () => {
  const d = build();
  const ads = cspOf(readFileSync(join(d, 'index.html'), 'utf8'));
  expect(ads['script-src']).toContain('https://www.googletagmanager.com');
  expect(ads['connect-src'].join(' ')).toContain('google-analytics.com');
  expect(ads['img-src'].join(' ')).toContain('googleads.g.doubleclick.net');
  expect(ads['frame-src']).toContain('https://td.doubleclick.net');
  expect(ads['script-src'].join(' ')).not.toContain("'unsafe-inline'");
  expect(ads['script-src']).toContain("'self'");
  const plain = cspOf(readFileSync(join(d, 'uygulama.html'), 'utf8'));
  expect(plain['frame-src']).toEqual(["'none'"]);
  expect(plain['script-src'].join(' ')).not.toContain('google');
});

// ---------- cerez.js: tarayıcıda davranış ----------
async function sayfa(page, { gpc = false } = {}) {
  const istekler = [];
  await page.route('**/*', async (route) => {
    const u = route.request().url();
    if (u.split('?')[0] === SITE + '/') return route.fulfill({ contentType: 'text/html', body: '<!doctype html><html><head><meta charset="utf-8"></head><body><main>anahtar</main><a href="#" data-cerez-ac id="ac">Çerez tercihlerini değiştir</a><script src="/cerez.js"></script></body></html>' });
    if (u === SITE + '/cerez.js') return route.fulfill({ contentType: 'application/javascript', body: CEREZ });
    if (/google|doubleclick/.test(u)) { istekler.push(u); return route.fulfill({ contentType: 'application/javascript', body: '/* sahte */' }); }
    return route.fulfill({ status: 204, body: '' });
  });
  if (gpc) await page.addInitScript(() => Object.defineProperty(navigator, 'globalPrivacyControl', { value: true }));
  return istekler;
}

test('ilk ziyaret: bant çıkar, Google\'a istek gitmez; Reddet: tercih saklanır, bant bir daha çıkmaz, istek yok', async ({ page }) => {
  const istekler = await sayfa(page);
  await page.goto(SITE + '/');
  const bant = page.getByRole('dialog', { name: 'Çerez tercihi' });
  await expect(bant).toBeVisible();
  await page.waitForTimeout(400);
  expect(istekler).toEqual([]);
  expect(await page.evaluate(() => window.anahtarCerez.durum())).toBe('sorulmadi');
  expect(await page.evaluate(() => window.anahtarCerez.donusum())).toBe(false);     // onay yok: dönüşüm gönderilmez
  await page.getByRole('button', { name: 'Reddet' }).click();
  await expect(bant).toHaveCount(0);
  expect(await page.evaluate(() => localStorage.getItem('anahtar_cerez'))).toBe('red');
  await page.reload();
  await expect(page.getByRole('dialog', { name: 'Çerez tercihi' })).toHaveCount(0);
  await page.waitForTimeout(300);
  expect(istekler).toEqual([]);
  expect(await page.evaluate(() => window.anahtarCerez.donusum())).toBe(false);
});

test('Kabul et: Google etiketi yüklenir (GTM ve AW yapılandırması), dönüşüm yalnız şimdi gönderilir; sonraki ziyarette yeniden sorulmaz', async ({ page }) => {
  const istekler = await sayfa(page);
  await page.goto(SITE + '/');
  await page.getByRole('button', { name: 'Tümünü Kabul Et' }).click();
  await expect.poll(() => istekler.length).toBeGreaterThan(0);
  expect(istekler[0]).toBe('https://www.googletagmanager.com/gtag/js?id=GTM-WJ2H39XD');
  const dl = await page.evaluate(() => window.dataLayer.map((x) => Array.from(x)));
  expect(dl.map((x) => x.join(':')).filter((x) => /^config/.test(x))).toEqual(['config:GTM-WJ2H39XD', 'config:AW-18586124217']);
  expect(await page.evaluate(() => window.anahtarCerez.donusum())).toBe(true);
  const olay = await page.evaluate(() => window.dataLayer.map((x) => Array.from(x)).find((x) => x[0] === 'event'));
  expect(olay).toEqual(['event', 'conversion', { send_to: 'AW-18586124217/2eb_CNXi9sMdELn_xp5F', value: 1, currency: 'TRY' }]);
  await page.reload();
  await expect(page.getByRole('dialog', { name: 'Çerez tercihi' })).toHaveCount(0);
  await expect.poll(() => istekler.filter((u) => u.includes('gtag/js')).length).toBeGreaterThan(1);   // onaylı ziyaretçide yeniden yüklenir
});

test('Global Privacy Control sinyali: bant çıkmaz, hiçbir şey yüklenmez, dönüşüm gönderilmez', async ({ page }) => {
  const istekler = await sayfa(page, { gpc: true });
  await page.goto(SITE + '/');
  await page.waitForTimeout(500);
  await expect(page.getByRole('dialog', { name: 'Çerez tercihi' })).toHaveCount(0);
  expect(istekler).toEqual([]);
  expect(await page.evaluate(() => window.anahtarCerez.donusum())).toBe(false);
});

test('"Çerez tercihlerini değiştir" bağlantısı bandı yeniden açar; onaydan sonra Reddet seçilirse sayfa yeniden açılır ve Google betiği yüklenmez', async ({ page }) => {
  const istekler = await sayfa(page);
  await page.goto(SITE + '/');
  await page.getByRole('button', { name: 'Tümünü Kabul Et' }).click();
  await expect.poll(() => istekler.length).toBeGreaterThan(0);
  await page.locator('#ac').click();
  await page.getByRole('button', { name: 'Reddet' }).click();
  await page.waitForLoadState('load');
  expect(await page.evaluate(() => localStorage.getItem('anahtar_cerez'))).toBe('red');
  const once = istekler.length;
  await page.waitForTimeout(500);
  expect(istekler.length).toBe(once);                                                  // yeniden açılan sayfada yeni Google isteği yok
  expect(await page.evaluate(() => typeof window.gtag)).toBe('undefined');
});

// ---------- uygulama tarafı ve politika ----------
test('kayıt tamamlanınca dönüşüm bildirilir (hesap açıldı ya da e-posta onayı bekliyor); hata durumunda bildirilmez; mobilde işlem yok', async () => {
  const s = read('app/src/auth/SignupForm.tsx');
  expect(s).toContain("import { trackSignup } from '../domain/ads';");
  expect(s).toMatch(/if \(e === 'CONFIRM' \|\| !e\) trackSignup\(\);/);
  const dir = mkdtempSync(join(tmpdir(), 'ads-'));
  const { buildSync } = await import('esbuild');
  const out = join(dir, 'a.mjs');
  buildSync({ entryPoints: [root('app/src/domain/ads.js')], bundle: true, format: 'esm', platform: 'node', outfile: out, logLevel: 'silent' });
  const A = await import(pathToFileURL(out).href);
  expect(typeof window).toBe('undefined');                                            // telefon: pencere nesnesi yok
  expect(A.trackSignup()).toBe(false);
  globalThis.window = { anahtarCerez: { donusum: () => true } };
  expect(A.trackSignup()).toBe(true);
  globalThis.window = { anahtarCerez: { donusum: () => { throw new Error('x'); } } };
  expect(A.trackSignup()).toBe(false);                                                // hata kayıt akışını bozmaz
  globalThis.window = { somethingElse: 1 };                                           // RN: window var, anahtarCerez yok
  expect(A.trackSignup()).toBe(false);
  delete globalThis.window;
});

test('gizlilik politikası: eski "çerez bandı gerekmez / reklam çerezi kullanmaz" beyanı kalktı; Google Ads, onay, geri alma ve yürürlük tarihi yazılı', () => {
  const g = read('app/public/gizlilik/index.html');
  expect(g).not.toMatch(/çerez bandı gerekmez/);
  expect(g).not.toContain('theme and language; no advertising or tracking cookies');
  for (const k of ['Google Ads', 'KVKK m. 5/1', 'Global Privacy Control', 'data-cerez-ac', 'Mobil uygulamada reklam ya da takip çerezi', '19 Aralık 2026']) expect(g, k).toContain(k);
  expect((g.match(/data-cerez-ac/g) || []).length).toBeGreaterThanOrEqual(2);          // Türkçe ve İngilizce bölüm
});

test('betik: yalnız onaydan sonra Google betiği yüklenir; uygulama kodu ve kimlikler sabit', () => {
  expect(CEREZ).toContain("var TAG = 'GTM-WJ2H39XD'");
  expect(CEREZ).toContain("var AW = 'AW-18586124217'");
  expect(CEREZ).toContain("var CONV = 'AW-18586124217/2eb_CNXi9sMdELn_xp5F'");
  expect(CEREZ).not.toMatch(/<script|eval\(|innerHTML/);                               // satır içi betik ya da dinamik kod yok (CSP)
});

// ---------- reklam kaynağı (utm) ----------
const KAYNAK = '/?utm_source=google&utm_medium=cpc&utm_campaign=goo_arama_evsahibi_2026-12';

test('utm kaynağı: onay yokken kaydedilmez ve kaynak() boş döner; Kabul edince kaydedilir ve kaynak() değerleri verir', async ({ page }) => {
  await sayfa(page);
  await page.goto(SITE + KAYNAK);
  expect(await page.evaluate(() => sessionStorage.getItem('anahtar_kaynak'))).toBeNull();
  expect(await page.evaluate(() => window.anahtarCerez.kaynak())).toEqual({});
  await page.getByRole('button', { name: 'Kabul et' }).click();
  expect(await page.evaluate(() => window.anahtarCerez.kaynak())).toEqual({ utm_source: 'google', utm_medium: 'cpc', utm_campaign: 'goo_arama_evsahibi_2026-12' });
});

test('utm kaynağı: ilk gelen kalır, güvensiz değerler atılır, Reddet / GPC varken boş', async ({ page }) => {
  await sayfa(page);
  await page.goto(SITE + '/?utm_source=google&utm_medium=%3Cscript%3E&utm_campaign=a%40b.com');
  await page.getByRole('button', { name: 'Kabul et' }).click();
  expect(await page.evaluate(() => window.anahtarCerez.kaynak())).toEqual({ utm_source: 'google' });   // medium ve campaign (e-posta biçimi) atıldı
  await page.goto(SITE + '/?utm_source=baska');
  expect(await page.evaluate(() => window.anahtarCerez.kaynak())).toEqual({ utm_source: 'google' });   // ilk kaynak kalır
  await page.evaluate(() => window.anahtarCerez.ac());
  await page.getByRole('button', { name: 'Reddet' }).click();
  await page.waitForLoadState();
  expect(await page.evaluate(() => sessionStorage.getItem('anahtar_kaynak'))).toBeNull();            // reddedilince silinir
});

test('utm kaynağı: Global Privacy Control varken hiçbir şey saklanmaz', async ({ page }) => {
  await sayfa(page, { gpc: true });
  await page.goto(SITE + KAYNAK);
  expect(await page.evaluate(() => sessionStorage.getItem('anahtar_kaynak'))).toBeNull();
  expect(await page.evaluate(() => window.anahtarCerez.kaynak())).toEqual({});
});

test('kayıt: signUp hesap bilgisine reklam kaynağını ekler; gizlilik politikası bunu anlatır', () => {
  const auth = read('app/src/auth/auth.tsx');
  expect(auth).toContain("import { signupSource } from '../domain/ads'");
  expect(auth).toContain('...signupSource()');
  const ads = read('app/src/domain/ads.js');
  expect(ads).toContain("['utm_source', 'utm_medium', 'utm_campaign']");
  expect(read('app/public/gizlilik/index.html')).toMatch(/utm_source, utm_medium, utm_campaign/);
});
