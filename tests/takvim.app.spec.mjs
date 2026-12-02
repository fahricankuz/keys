// Ortak takvim (app-ui/datepick.tsx): web (masaüstü ve telefon ölçüsü) ve uygulamada aynı takvim açılır. Tarayıcının kendi tarih seçicisi yoktur.
// Açılır, aya gidilir, gün seçilir; Esc ve "Vazgeç" kapatır; "Bugün" bugünü seçer; telefonda ekrana sığar, gün hedefleri en az 40 px.
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';
import { pickDate, tarihAdi } from './tarih-yardimci.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8323;
let server, errors;
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
test.beforeEach(async ({ page }) => {
  errors = watchErrors(page);
  const d = seed();
  d.tables.properties[0].contract_end = new Date(Date.now() + 20 * 86400000).toISOString().slice(0, 10);
  await page.addInitScript((x) => { if (!localStorage.getItem('__fakedb')) localStorage.setItem('__fakedb', JSON.stringify(x)); }, d);
});
test.afterEach(() => { expect(errors).toEqual([]); });
const url = (p) => `http://localhost:${PORT}${p}`;
const SHOT = process.env.BELGE_SHOT_DIR;

async function openForm(page) {
  await page.goto(url('/giris/mulk-sahibi'));
  await page.evaluate(() => { const d = JSON.parse(localStorage.getItem('__fakedb')); d.session = null; localStorage.setItem('__fakedb', JSON.stringify(d)); });
  await page.goto(url('/giris/mulk-sahibi'));
  await page.getByLabel('E-posta').fill('ev@ornek.com');
  await page.getByLabel('Şifre', { exact: true }).fill(PW);
  await page.getByRole('button', { name: 'Giriş yap' }).click();
  await pickRole(page);
  await page.goto(url('/uygulama/mulk?pid=p1'));
  await page.getByRole('link', { name: 'Ödemeler', exact: true }).or(page.getByRole('button', { name: 'Ödemeler', exact: true })).first().click();
  await page.getByRole('button', { name: 'Artışı hesapla ve teklif gönder' }).click();
  await page.getByRole('button', { name: 'Bildirim belgesi hazırla' }).click();
}
// Tarayıcı Europe/Istanbul saatindedir (playwright.config.mjs); gün, makinenin saat diliminden değil oradan hesaplanır (gece yarısı çevresinde UTC ile ayrışır).
const iso = (ms) => new Date(ms).toLocaleDateString('sv-SE', { timeZone: 'Europe/Istanbul' });
const today = () => iso(Date.now());

test('masaüstü: tarih alanı ortak takvimi açar; ay gez, gün seç, Esc ve Bugün', async ({ page }) => {
  await openForm(page);
  // Tarayıcının kendi tarih alanı yok (input type=date).
  await expect(page.locator('input[type="date"]')).toHaveCount(0);
  const field = page.getByRole('button', { name: /^Belge tarihi \*: / });
  await field.click();
  await expect(page.getByRole('button', { name: 'Bugün', exact: true })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Sonraki ay', exact: true })).toBeVisible();
  await page.waitForTimeout(500);                                       // açılış animasyonu bitsin
  if (SHOT) await page.screenshot({ path: SHOT + '/takvim-masaustu.png' });
  await page.keyboard.press('Escape');
  await expect(page.getByRole('button', { name: 'Bugün', exact: true })).toHaveCount(0);       // Esc kapatır
  await expect(page.getByText('Kira bedeli artış bildirimi').first()).toBeVisible();            // yalnız takvim kapanır, altındaki form açık kalır
  // Başka bir aya git ve günü seç; alan seçilen tarihi gösterir.
  const target = iso(Date.now() + 75 * 86400000);
  await pickDate(page, 'Belge tarihi *', target);
  await expect(page.getByRole('button', { name: 'Belge tarihi *: ' + tarihAdi(target) })).toBeVisible();
  // "Bugün" bugünü seçer ve kapanır.
  await page.getByRole('button', { name: /^Belge tarihi \*: / }).click();
  await page.getByRole('button', { name: 'Bugün', exact: true }).click();
  await expect(page.getByRole('button', { name: 'Belge tarihi *: ' + tarihAdi(today()) })).toBeVisible();
  // "Vazgeç" değeri değiştirmeden kapatır.
  await page.getByRole('button', { name: /^Belge tarihi \*: / }).click();
  await page.getByRole('button', { name: 'Vazgeç', exact: true }).click();
  await expect(page.getByRole('button', { name: 'Belge tarihi *: ' + tarihAdi(today()) })).toBeVisible();
});

test('telefon ölçüsü: takvim ekrana sığar, gün hedefleri en az 40 px, aynı takvim', async ({ page }) => {
  await page.setViewportSize({ width: 360, height: 740 });
  await openForm(page);
  await page.getByRole('button', { name: /^Belge tarihi \*: / }).click();
  const prev = page.getByRole('button', { name: 'Önceki ay', exact: true });
  await expect(prev).toBeVisible();
  const first = page.getByRole('button', { name: tarihAdi(today()), exact: true });
  const box = await first.boundingBox();
  expect(box.width).toBeGreaterThanOrEqual(40); expect(box.height).toBeGreaterThanOrEqual(40);
  // Takvim kartı ekran genişliğine sığar (yatay taşma yok).
  const right = await page.getByRole('button', { name: 'Sonraki yıl', exact: true }).evaluate((e) => e.getBoundingClientRect().right);
  expect(right).toBeLessThanOrEqual(360);
  await page.waitForTimeout(500);
  if (SHOT) await page.screenshot({ path: SHOT + '/takvim-telefon.png' });
});
