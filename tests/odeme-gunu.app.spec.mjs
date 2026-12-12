// AVM'de ödeme günü (ekran): otomatik kira panelinde kira günü seçilmeden açılmaz; "Ayın son günü" seçilir, ortak gider günü ayrı;
// kapatırken gün sorulmaz; mağaza satırında vade görünür; migration öncesi (rent_due_day sütunu yok) panel eski düzende açılır, kapanır.
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, ID, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8331;
let server, errors;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
test.beforeEach(({ page }) => { errors = watchErrors(page); });
test.afterEach(() => { expect(errors).toEqual([]); });
const url = (p) => `http://localhost:${PORT}${p}`;
const db = (page) => page.evaluate(() => JSON.parse(localStorage.getItem('__fakedb')).tables);

function data(auto) {
  const d = seed();
  const at = new Date().toISOString();
  d.tables.organizations = [{ id: 'o1', name: 'Kordon AVM', sector: 'avm', modules: ['kira', 'ortak_gider', 'doluluk', 'rapor'], status: 'active', units: null, created_at: at }];
  d.tables.org_roles = [];
  d.tables.org_members = [{ org_id: 'o1', user_id: ID.landlord, role_id: null, is_master: true, created_at: at }];
  d.tables.memberships = d.tables.memberships.filter((x) => x.user_id !== ID.tenant);
  d.tables.site_units = [{ id: 'u1', org_id: 'o1', block: 'Zemin', no: 'Z-1', area: 200, rent: 20000, currency: 'TRY', payer: 'kiraci', index_kind: 'tufe', lease_end: '2029-12-31', created_at: at }];
  d.tables.site_residents = [{ id: 'r1', org_id: 'o1', unit_id: 'u1', user_id: ID.tenant, role: 'kiraci', name: 'Moda Giyim', code: 'S1111111', created_at: at }];
  d.tables.site_auto = auto ? [auto] : [];
  return d;
}
async function login(page, d) {
  await page.addInitScript((x) => { if (!localStorage.getItem('__fakedb')) localStorage.setItem('__fakedb', JSON.stringify(x)); }, d);
  await page.goto(url('/giris/mulk-sahibi'));
  await page.getByLabel('E-posta').fill('ev@ornek.com');
  await page.getByLabel('Şifre', { exact: true }).fill(PW);
  await page.getByRole('button', { name: 'Giriş yap' }).click();
  await pickRole(page);
  await expect(page).toHaveURL(/\/uygulama\/site$/);
}

test('kira günü seçilmeden açılmaz; ayın son günü ve ortak gider günü kaydedilir; kapatırken gün sorulmaz; mağazada vade görünür', async ({ page }) => {
  await login(page, data(null));
  await page.getByRole('link', { name: 'Mağazalar', exact: true }).first().click();
  await expect(page.getByText('Ödeme günü yok')).toBeVisible();
  await page.getByRole('link', { name: 'Kira', exact: true }).first().click();
  await page.getByRole('button', { name: 'Otomatik kirayı aç' }).click();
  await page.getByRole('button', { name: 'Aç ve kaydet' }).click();
  await expect(page.getByText('Kira ödeme gününü seç (1–31 ya da ayın son günü).')).toBeVisible();
  await page.getByRole('checkbox', { name: 'Ayın son günü' }).first().click();
  await expect(page.getByText('Her ayın son günü (Şubat’ta 28 ya da 29).')).toBeVisible();
  await expect(page.getByText('Boş bırakırsan: ayın son günü')).toBeVisible();          // ortak gider boşsa kira günü
  await page.getByLabel('Ortak gider (aidat) ödeme günü').fill('10');
  await page.getByRole('button', { name: 'Aç ve kaydet' }).click();
  await expect.poll(async () => (await db(page)).site_auto[0]).toMatchObject({ enabled: true, rent_due_day: 31, due_day: 10 });
  await expect(page.getByText(/Kira: ayın son günü\. Ortak gider: her ayın 10\. günü\./)).toBeVisible();
  // Kapat: gün sorulmaz, günler kalır.
  await page.getByRole('button', { name: 'Değiştir' }).click();
  await page.getByRole('button', { name: 'Otomatik kirayı kapat' }).click();
  await expect.poll(async () => (await db(page)).site_auto[0]).toMatchObject({ enabled: false, rent_due_day: 31, due_day: 10 });
  await page.getByRole('link', { name: 'Mağazalar', exact: true }).first().click();
  await page.getByRole('button', { name: /Zemin · Z-1/ }).first().click();          // satır açılınca ayrıntı
  await expect(page.getByText(/Vade: ay sonu/).first()).toBeVisible();
  await expect(page.getByText('Ödeme günü yok')).toHaveCount(0);
});

test('migration öncesi (rent_due_day yok): panel gün alanı olmadan açılır ve kapanır', async ({ page }) => {
  await login(page, data({ org_id: 'o1', enabled: true, run_day: 1, due_day: 10, start_month: null, last_month: null }));
  await page.getByRole('link', { name: 'Kira', exact: true }).first().click();
  await page.getByRole('button', { name: 'Değiştir' }).click();
  await expect(page.getByLabel('Kira ödeme günü')).toHaveCount(0);
  await page.getByRole('button', { name: 'Otomatik kirayı kapat' }).click();
  await expect.poll(async () => (await db(page)).site_auto[0]).toMatchObject({ enabled: false, due_day: 10 });
  expect('rent_due_day' in (await db(page)).site_auto[0]).toBe(false);
});
