// Doldurulan belge formu (kira artış bildirimi): mülk sahibinin "Artışı hesapla" ekranında form açılır, alanlar mülkten dolar,
// sorumluluk onayı işaretlenmeden belge açılmaz; onaylanınca belge yeni pencerede, girilen bilgilerle ve uyarıyla açılır.
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';
import { pickDate } from './tarih-yardimci.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8321;
let server, errors;
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
test.beforeEach(async ({ page }) => {
  errors = watchErrors(page);
  const d = seed();
  const soon = new Date(Date.now() + 20 * 86400000).toISOString().slice(0, 10);
  d.tables.properties[0].contract_end = soon;
  await page.addInitScript((x) => { if (!localStorage.getItem('__fakedb')) localStorage.setItem('__fakedb', JSON.stringify(x)); }, d);
});
test.afterEach(() => { expect(errors).toEqual([]); });
const url = (p) => `http://localhost:${PORT}${p}`;

test('kira artış bildirimi: form mülkten dolar, onay olmadan açılmaz, onayla belge girilen bilgilerle açılır', async ({ page, context }) => {
  await page.goto(url('/giris/mulk-sahibi'));
  await page.evaluate(() => { const d = JSON.parse(localStorage.getItem('__fakedb')); d.session = null; localStorage.setItem('__fakedb', JSON.stringify(d)); });
  await page.goto(url('/giris/mulk-sahibi'));
  await page.getByLabel('E-posta').fill('ev@ornek.com');
  await page.getByLabel('Şifre', { exact: true }).fill(PW);
  await page.getByRole('button', { name: 'Giriş yap' }).click();
  await pickRole(page);
  await page.goto(url('/uygulama/mulk?pid=p1'));
  await expect(page.getByText('Moda Dairesi').first()).toBeVisible({ timeout: 15000 });
  await page.getByRole('link', { name: 'Ödemeler', exact: true }).or(page.getByRole('button', { name: 'Ödemeler', exact: true })).first().click();
  await page.getByRole('button', { name: 'Artışı hesapla ve teklif gönder' }).click();
  await page.getByLabel('Son 12 aylık TÜFE ortalaması (%)').fill('40');
  await page.getByRole('button', { name: 'Bildirim belgesi hazırla' }).click();
  // Alanlar mülkten ve hesaptan dolar.
  await expect(page.getByLabel('Mülk / adres *')).toHaveValue(/Moda Dairesi/);
  await expect(page.getByLabel('Mülk sahibi (ad soyad ya da unvan) *')).toHaveValue('Ayşe Mülk');
  await expect(page.getByLabel('Kiracı (ad soyad ya da unvan) *')).toHaveValue('Mehmet Kiracı');
  await expect(page.getByLabel('Artış oranı (%) *')).toHaveValue('40');
  const open = page.getByRole('button', { name: 'PDF hazırla' });
  // Yasal üst sınır (TÜFE %40 → en çok ₺42.000): altı serbest, oran ve yeni kira birbirini hesaplar, üstü uyarı verir.
  const rate = page.getByLabel('Artış oranı (%) *'), newRent = page.getByLabel('Yeni kira (₺) *');
  await expect(page.getByText('Yasal üst sınır: TÜFE %40, en çok ₺42.000.')).toBeVisible();
  await expect(page.getByText('Girdiğin artış yasal üst sınırı aşıyor')).toHaveCount(0);
  await newRent.fill('36.000');                                          // yeni kirayı gir → oran hesaplanır
  await expect(rate).toHaveValue('20');
  await expect(page.getByText('Girdiğin artış yasal üst sınırı aşıyor')).toHaveCount(0);
  await rate.fill('10');                                                 // oranı gir → yeni kira hesaplanır
  await expect(newRent).toHaveValue(/33\.000/);
  await rate.fill('50');                                                 // sınırın üstü → uyarı
  await expect(page.getByText('Girdiğin artış yasal üst sınırı aşıyor (TÜFE %40, en çok ₺42.000)', { exact: false })).toBeVisible();
  await page.getByText('Girdiğin artış yasal üst sınırı aşıyor').scrollIntoViewIfNeeded();
  await page.screenshot({ path: process.env.BELGE_SHOT_DIR ? process.env.BELGE_SHOT_DIR + '/form-3-ust-sinir.png' : undefined, fullPage: true });
  await rate.fill('40');                                                 // sınıra geri dön
  await expect(newRent).toHaveValue(/42\.000/);
  await expect(page.getByText('Girdiğin artış yasal üst sınırı aşıyor')).toHaveCount(0);
  await expect(open).toBeDisabled();                                   // onay ve zorunlu alanlar yok
  await page.screenshot({ path: process.env.BELGE_SHOT_DIR ? process.env.BELGE_SHOT_DIR + '/form-1-bos.png' : undefined, fullPage: true });
  await page.getByText('Girdiğim bilgilerin doğruluğundan', { exact: false }).first().click();   // sorumluluk onayı
  await page.getByRole('radio', { name: 'Elden imza karşılığı' }).click();
  await expect(open).toBeEnabled();                                    // tarih sözleşme bitişinden dolu; onay ve alanlar tamam
  await pickDate(page, 'Yeni kiranın geçerli olacağı tarih *', '2026-12-25');     // ortak takvim: ayı bul, günü seç
  await expect(open).toBeEnabled();
  await expect(page.getByLabel('Yeni kira (₺) *')).toHaveValue(/42\.000/);    // oran 40 → öneri 42.000 (kullanıcı değiştirebilir)
  await page.screenshot({ path: process.env.BELGE_SHOT_DIR ? process.env.BELGE_SHOT_DIR + '/form-2-hazir.png' : undefined, fullPage: true });
  // Masaüstünde belge yeni sekmede PDF olarak açılır (içeriği tests/belge-form-pdf.spec.mjs doğrular): üretilen PDF blob'u izlenir (başsız tarayıcıda görüntüleyici yoktur).
  await page.evaluate(() => { window.__pdf = []; const o = URL.createObjectURL.bind(URL); URL.createObjectURL = (b) => { window.__pdf.push({ type: b.type, size: b.size }); return o(b); }; });
  const popup = context.waitForEvent('page');
  await open.click();
  const sekme = await popup;
  await expect.poll(() => page.evaluate(() => window.__pdf.find((x) => x.type === 'application/pdf')?.size || 0), { timeout: 20000 }).toBeGreaterThan(20000);   // Inter gömülü PDF
  await expect(page.getByText('PDF hazırlanamadı')).toHaveCount(0);
  await sekme.close();
});
