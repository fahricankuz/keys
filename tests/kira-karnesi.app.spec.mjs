// Anahtar Kullanıcı Özeti (eski kira karnesi, Aşama 4): mülk sahibi kiracılığı bitirince eski kiracı arşivinde dönemin özetini görür
// (onaylı ödeme, zamanında sayısı, depozito sonucu, sabit uyarı; doğrulama kodu ve puan yok); bağlantı sayfası özeti gösterir; mülk sahibi görmez.
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8317;
let server, errors;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
test.beforeEach(async ({ page }) => {
  errors = watchErrors(page);
  const d = seed();
  d.tables.properties[0].start_date = '2026-09-01';
  d.tables.properties[0].deposit = 60000;
  // Ödeme günü 5: Eylül ve Kasım zamanında, Ekim 5 gün geç.
  d.tables.payments = [['2026-09', '2026-09-03'], ['2026-10', '2026-10-10'], ['2026-11', '2026-11-04']]
    .map(([month, paid_on]) => ({ property_id: 'p1', month, kind: 'kira', status: 'approved', amount: 30000, paid_on }));
  d.tables.property_shared[0].move_out = { started: Date.now(), date: '2026-11-20', rooms: [], deductions: [{ id: 'k1', label: 'Boya', amount: 2000, note: '' }],
    tenantOk: true, landlordOk: true, refunded: { amount: 58000, date: '2026-11-25' } };
  await page.addInitScript((x) => { if (!localStorage.getItem('__fakedb')) localStorage.setItem('__fakedb', JSON.stringify(x)); }, d);
});
test.afterEach(() => { expect(errors).toEqual([]); });
const url = (p) => `http://localhost:${PORT}${p}`;
const db = (page) => page.evaluate(() => JSON.parse(localStorage.getItem('__fakedb')));
async function login(page, entry, email) {
  await page.goto(url(entry));
  await page.evaluate(() => { const d = JSON.parse(localStorage.getItem('__fakedb')); d.session = null; localStorage.setItem('__fakedb', JSON.stringify(d)); });
  await page.goto(url(entry));
  await page.getByLabel('E-posta').fill(email);
  await page.getByLabel('Şifre', { exact: true }).fill(PW);
  await page.getByRole('button', { name: 'Giriş yap' }).click();
  await pickRole(page);
}

test('kiracılık bitince eski kiracı özetini görür, bağlantısı açılır; mülk sahibi özeti görmez', async ({ page }) => {
  await login(page, '/giris/mulk-sahibi', 'ev@ornek.com');
  await page.goto(url('/uygulama/mulk?pid=p1'));
  await page.getByRole('button', { name: 'Kiracılığı bitir' }).first().click();
  await page.getByRole('button', { name: 'Kiracılığı bitir' }).last().click();
  await expect(page.getByText('Önceki kiracılar', { exact: true }).first()).toBeVisible({ timeout: 15000 });
  const tid = (await db(page)).tables.tenancies[0].id;
  // Mülk sahibi aynı arşivi açar: karne kartı yok.
  await page.goto(url('/uygulama/arsiv?t=' + tid));
  await expect(page.getByText('Çıkış ve depozito')).toBeVisible({ timeout: 15000 });
  await expect(page.getByText('Anahtar Kullanıcı Özeti', { exact: true })).toHaveCount(0);
  // Eski kiracı.
  await login(page, '/giris/kiraci', 'kiraci@ornek.com');
  await page.goto(url('/uygulama/arsiv?t=' + tid));
  await expect(page.getByText('Anahtar Kullanıcı Özeti', { exact: true })).toBeVisible({ timeout: 15000 });
  await expect(page.getByText('2/3', { exact: true })).toBeVisible();                  // 3 ödemenin 2'si zamanında (puan ya da oran yok)
  await expect(page.getByText(/Doğrulama kodu/)).toHaveCount(0);
  await expect(page.getByText(/₺60\.000 alındı · ₺58\.000 iade edildi · ₺2\.000 kesinti/).first()).toBeVisible();
  await expect(page.getByText(/resmi belge değildir ve anahtar tarafından doğrulanmaz/).first()).toBeVisible();
  const cert = (await db(page)).tables.rent_certificates.find((r) => r.kind === 'karne');
  expect(cert).toMatchObject({ tenancy_id: tid, data: { months: 3, on_time: 2, on_time_rate: 67, late: 1, avg_delay: 5 } });
  // Bağlantı sayfası (eski /belge?kod= bağlantısı) yalnız özeti gösterir.
  await page.goto(url('/belge?kod=' + cert.code));
  await expect(page.getByText('Anahtar Kullanıcı Özeti')).toBeVisible({ timeout: 15000 });
  await expect(page.getByText(/resmi belge değildir/)).toBeVisible();
  await expect(page.getByText(/Doğrulandı|Doğrulama kodu/)).toHaveCount(0);
  await expect(page.getByText('5 gün geç')).toBeVisible();
  await expect(page.getByText(/Kiralama dönemi: 1 Eylül 2026 – 20 Kasım 2026/)).toBeVisible();
});
