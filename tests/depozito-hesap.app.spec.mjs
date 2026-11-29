// Depozito hesabı (Aşama 3): web sitesindeki ücretsiz hesaplayıcı (kira adedi / aynen, faiz, kesinti, 3 kira uyarısı) ve uygulamadaki
// çıkış sürecinde yöntem seçimi (kira adedi varsayılan; mülk sahibi değiştirir, onaylar sıfırlanır, kiracı yöntemi görür).
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8316;
let server, errors;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
test.beforeEach(async ({ page }) => { errors = watchErrors(page); });
test.afterEach(() => { expect(errors).toEqual([]); });
const url = (p) => `http://localhost:${PORT}${p}`;
const db = (page) => page.evaluate(() => JSON.parse(localStorage.getItem('__fakedb')));

test('hesaplayıcı: 2 kira verildiyse güncel kiranın 2 katı; aynen iade; faiz ve kesinti; 3 kira uyarısı', async ({ page }) => {
  await page.goto(url('/depozito-hesaplama'));
  await expect(page.getByRole('heading', { level: 1 })).toContainText('Depozito iade');
  await page.getByLabel('Verilen depozito (₺)').fill('60000');
  await page.getByLabel('Girişteki aylık kira (₺)').fill('30000');
  await page.getByLabel('Çıkıştaki aylık kira (₺)').fill('45000');
  await expect(page.getByText('₺90.000', { exact: true })).toBeVisible();
  await page.getByLabel('Banka faizi (₺)').fill('1500');
  await page.getByLabel('Kesintiler (₺)').fill('5000');
  await expect(page.getByText('₺86.500', { exact: true })).toBeVisible();
  await page.getByRole('button', { name: 'Alınan tutar (aynen)' }).click();
  await expect(page.getByText('₺56.500', { exact: true })).toBeVisible();
  await page.getByLabel('Verilen depozito (₺)').fill('100000');
  await expect(page.getByText(/3 aylık kirayı \(₺90\.000\) aşıyor/)).toBeVisible();
});

test('çıkış süreci: yeni çıkış kira adedi yöntemiyle başlar; mülk sahibi aynen iadeye çevirir, onaylar sıfırlanır', async ({ page }) => {
  const d = seed();
  d.tables.properties[0].deposit = 60000;
  d.tables.property_shared[0].move_out = { started: Date.now(), date: '2026-11-20', rooms: [], deductions: [], tenantOk: false, landlordOk: true,
    refunded: null, method: 'oran', rentStart: 15000, interest: 0 };
  await page.addInitScript((x) => { if (!localStorage.getItem('__fakedb')) localStorage.setItem('__fakedb', JSON.stringify(x)); }, d);
  await page.goto(url('/giris/mulk-sahibi'));
  await page.getByLabel('E-posta').fill('ev@ornek.com');
  await page.getByLabel('Şifre', { exact: true }).fill(PW);
  await page.getByRole('button', { name: 'Giriş yap' }).click();
  await pickRole(page);
  await page.goto(url('/uygulama/mulk?pid=p1&sub=cikis'));
  await expect(page.getByText('Depozito nasıl iade edilir?')).toBeVisible({ timeout: 15000 });
  await expect(page.getByText(/Güncel depozito \(4 kira ×/)).toBeVisible();
  await page.getByRole('button', { name: 'Alınan tutar (aynen)' }).click();
  await expect(page.getByText(/Güncel depozito/)).toHaveCount(0);
  await expect.poll(async () => (await db(page)).tables.property_shared[0].move_out.method).toBe('aynen');
  expect((await db(page)).tables.property_shared[0].move_out.landlordOk).toBe(false);
});
