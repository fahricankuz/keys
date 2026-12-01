// Ticari çıkış (Aşama 5c + 5d): AVM'de mağazanın son kiracısı kaldırılırken teslim tarihi ve depozito sonucu sorulur; kira adedi yöntemiyle
// iade tutarı hesaplanır (domain/deposit.js), kayıt birimin sözleşme geçmişine yazılır, birimde tarihler ve depozito boşalır, kira kalır.
// Teminat mektubunda "Mektup iade edildi" seçilir. Geçmiş, birim satırında "Sözleşme geçmişi" olarak görünür.
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, ID, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8326;
let server, errors;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
test.beforeEach(({ page }) => { errors = watchErrors(page); });
test.afterEach(() => { expect(errors).toEqual([]); });
const url = (p) => `http://localhost:${PORT}${p}`;
const db = (page) => page.evaluate(() => JSON.parse(localStorage.getItem('__fakedb')));

function data() {
  const d = seed();
  const at = new Date().toISOString();
  d.tables.organizations = [{ id: 'o1', name: 'Moda AVM', sector: 'avm', modules: ['aidat', 'duyuru', 'rapor'], status: 'active', units: null, created_at: at }];
  d.tables.org_roles = [];
  d.tables.org_members = [{ org_id: 'o1', user_id: ID.landlord, role_id: null, is_master: true, created_at: at }];
  d.tables.site_units = [
    { id: 'u1', org_id: 'o1', block: '', no: 'Z-12', area: 80, rent: 30000, currency: 'TRY', turnover_rate: 5, lease_start: '2025-01-01', lease_end: '2027-12-31',
      deposit_amount: 60000, deposit_currency: 'TRY', deposit_kind: 'nakit', deposit_on: '2025-01-01', payer: 'kiraci', created_at: at },
    { id: 'u2', org_id: 'o1', block: '', no: 'Z-14', area: 60, rent: 20000, currency: 'TRY', lease_start: '2026-01-01',
      deposit_amount: 100000, deposit_currency: 'TRY', deposit_kind: 'teminat', deposit_bank: 'Örnek Bank', deposit_until: '2027-01-01', payer: 'kiraci', created_at: at }
  ];
  d.tables.site_residents = [
    { id: 'r1', org_id: 'o1', unit_id: 'u1', user_id: null, role: 'kiraci', name: 'Kafe Ltd.', code: 'S1111111', created_at: at },
    { id: 'r2', org_id: 'o1', unit_id: 'u2', user_id: null, role: 'kiraci', name: 'Butik AŞ', code: 'S2222222', created_at: at }
  ];
  d.tables.site_charges = [];
  return d;
}
async function login(page) {
  await page.addInitScript((x) => { if (!localStorage.getItem('__fakedb')) localStorage.setItem('__fakedb', JSON.stringify(x)); }, data());
  await page.goto(url('/giris/mulk-sahibi'));
  await page.getByLabel('E-posta').fill('ev@ornek.com');
  await page.getByLabel('Şifre', { exact: true }).fill(PW);
  await page.getByRole('button', { name: 'Giriş yap' }).click();
  await pickRole(page);
}
async function openPerson(page, unit, name) {
  await page.goto(url('/uygulama/site'));
  await page.getByRole('link', { name: 'Mağazalar', exact: true }).first().click();
  await page.getByRole('button', { name: new RegExp(unit) }).first().click();
  await page.getByText(name, { exact: true }).last().click();
  await expect(page.getByRole('button', { name: 'Kişiyi kaldır' })).toBeVisible({ timeout: 15000 });
}

test('nakit depozito: kira adedi ile iade hesaplanır, kesinti düşer; sözleşme geçmişe yazılır, birimde depozito boşalır, kira kalır', async ({ page }) => {
  await login(page);
  await openPerson(page, 'Z-12', 'Kafe Ltd.');
  await page.getByRole('button', { name: 'Kişiyi kaldır' }).click();
  await expect(page.getByText('Kiracı çıkışı', { exact: true })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Ayrılışı kaydet' })).toBeDisabled();   // sözleşme bitti mi sürüyor mu seçilmeden kaydedilmez
  await page.getByText('Sözleşme bitti, kiracı çıkıyor', { exact: true }).click();
  // Sahte arka uçta girişteki kira = güncel kira (30.000): depozito 2 kira, iade 60.000; aynen iade de 60.000.
  await expect(page.getByText(/kiranın 2 katıydı/)).toBeVisible();
  await expect(page.getByText('₺60.000', { exact: true }).last()).toBeVisible();
  await page.getByLabel('Kesinti (varsa)').fill('5000');
  await page.getByLabel('Kesinti nedeni').fill('boya');
  await expect(page.getByText('₺55.000', { exact: true })).toBeVisible();
  await page.getByLabel('Teslim notu (isteğe bağlı)').fill('Anahtarlar teslim alındı');
  const save = page.getByRole('button', { name: 'Ayrılışı kaydet' });
  await expect(save).toBeEnabled();
  await save.click();
  await expect.poll(async () => (await db(page)).tables.site_residents.map((r) => r.id)).toEqual(['r2']);
  const T = (await db(page)).tables;
  const l = T.site_unit_leases.find((x) => x.unit_id === 'u1');
  expect(l).toMatchObject({ tenant: 'Kafe Ltd.', rent: 30000, deposit_amount: 60000, deposit_method: 'oran', deposit_deducted: 5000, deposit_refund: 55000,
    deposit_cut_reason: 'boya', handover_note: 'Anahtarlar teslim alındı' });
  expect(l.handover_on).toMatch(/^\d{4}-\d{2}-\d{2}$/);
  const u = T.site_units.find((x) => x.id === 'u1');
  expect([u.rent, u.turnover_rate, u.lease_start, u.deposit_amount]).toEqual([30000, 5, null, null]);
  // Birim satırında sözleşme geçmişi.
  await page.goto(url('/uygulama/site'));
  await page.getByRole('link', { name: 'Mağazalar', exact: true }).first().click();
  await page.getByRole('button', { name: /Z-12/ }).first().click();
  await expect(page.getByText('Sözleşme geçmişi (1)')).toBeVisible();
  await page.getByText(/Kafe Ltd\. · Ayrılış/).click();
  await expect(page.getByText('boya', { exact: false }).first()).toBeVisible();
});

test('teminat mektubu: yöntem sorulmaz, "Mektup iade edildi" ile iade günü yazılır', async ({ page }) => {
  await login(page);
  await openPerson(page, 'Z-14', 'Butik AŞ');
  await page.getByRole('button', { name: 'Kişiyi kaldır' }).click();
  await page.getByText('Sözleşme bitti, kiracı çıkıyor', { exact: true }).click();
  await expect(page.getByText('Teminat mektubu', { exact: true })).toBeVisible();
  await expect(page.getByText('Depozito nasıl iade edilir?')).toHaveCount(0);
  await page.getByText('Mektup iade edildi', { exact: true }).click();
  await page.getByRole('button', { name: 'Ayrılışı kaydet' }).click();
  await expect.poll(async () => (await db(page)).tables.site_residents.map((r) => r.id)).toEqual(['r1']);
  const l = (await db(page)).tables.site_unit_leases.find((x) => x.unit_id === 'u2');
  expect(l).toMatchObject({ tenant: 'Butik AŞ', deposit_kind: 'teminat', deposit_method: null, deposit_refund: null });
  expect(l.deposit_returned_on).toMatch(/^\d{4}-\d{2}-\d{2}$/);
});

test('"sözleşme sürüyor": yalnız kişi kaldırılır, birimdeki sözleşme ve depozito kalır, geçmiş yazılmaz', async ({ page }) => {
  await login(page);
  await openPerson(page, 'Z-12', 'Kafe Ltd.');
  await page.getByRole('button', { name: 'Kişiyi kaldır' }).click();
  await page.getByText('Sözleşme sürüyor, yalnız kişiyi kaldır', { exact: true }).click();
  await expect(page.getByText('Birimdeki sözleşme ve depozito olduğu gibi kalır.')).toBeVisible();
  await expect(page.getByText('Teslim tarihi')).toHaveCount(0);
  await page.getByRole('button', { name: 'Ayrılışı kaydet' }).click();
  await expect.poll(async () => (await db(page)).tables.site_residents.map((r) => r.id)).toEqual(['r2']);
  const T = (await db(page)).tables;
  expect((T.site_unit_leases || []).length).toBe(0);
  expect(T.site_units.find((x) => x.id === 'u1')).toMatchObject({ lease_start: '2025-01-01', deposit_amount: 60000 });
});
