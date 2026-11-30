// Malik değişimi (Aşama 5b): yönetim malik kaydında "Malik değişti (satış)" der; yeni malikin adı ve borç seçimi olmadan kaydedilmez;
// kaydedilince eski malik kalkar, borç eski malikte kalır, yeni malikin davet ekranı açılır; kiracı yerinde kalır.
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, ID, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8319;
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
  d.tables.organizations = [{ id: 'o1', name: 'Atakum Sitesi', sector: 'site', modules: ['aidat', 'duyuru', 'rapor'], status: 'active', units: null, created_at: at }];
  d.tables.org_roles = [];
  d.tables.org_members = [{ org_id: 'o1', user_id: ID.landlord, role_id: null, is_master: true, created_at: at }];
  d.tables.site_units = [{ id: 'u1', org_id: 'o1', block: 'A', no: '1', area: 100, share: 1, aidat: 1500, payer: 'malik', created_at: at }];
  d.tables.site_residents = [
    { id: 'r1', org_id: 'o1', unit_id: 'u1', user_id: null, role: 'malik', name: 'Eski Malik', code: 'S1111111', created_at: at },
    { id: 'r2', org_id: 'o1', unit_id: 'u1', user_id: null, role: 'kiraci', name: 'Kalan Kiracı', code: 'S2222222', created_at: at }
  ];
  d.tables.site_charges = [{ id: 'c1', org_id: 'o1', unit_id: 'u1', month: '2026-10', kind: 'aidat', title: '', amount: 1500, status: 'open', paid_amount: 0, created_at: at }];
  return d;
}

test('malik değişimi: ad ve borç seçimi zorunlu; eski malik kalkar, borç onda kalır, yeni malikin daveti açılır, kiracı kalır', async ({ page }) => {
  await page.addInitScript((x) => { if (!localStorage.getItem('__fakedb')) localStorage.setItem('__fakedb', JSON.stringify(x)); }, data());
  await page.goto(url('/giris/mulk-sahibi'));
  await page.getByLabel('E-posta').fill('ev@ornek.com');
  await page.getByLabel('Şifre', { exact: true }).fill(PW);
  await page.getByRole('button', { name: 'Giriş yap' }).click();
  await pickRole(page);
  await page.goto(url('/uygulama/site'));
  await page.getByRole('link', { name: 'Daireler', exact: true }).first().click();
  await page.getByRole('button', { name: /A Blok No 1/ }).first().click();
  await page.getByText('Eski Malik', { exact: true }).last().click();
  await page.getByRole('button', { name: 'Malik değişti (satış)' }).click();
  await expect(page.getByText('Eski Malik için ödenmemiş 1 tahakkuk var, toplam ₺1.500.')).toBeVisible();
  const save = page.getByRole('button', { name: 'Malik değişimini kaydet' });
  await expect(save).toBeDisabled();
  await page.getByLabel('Yeni malikin adı soyadı').fill('Yeni Malik');
  await expect(save).toBeDisabled();                                    // borç seçimi yok
  await page.getByText('Eski sakinde kalsın', { exact: true }).click();
  await expect(save).toBeEnabled();
  await save.click();
  await expect(page.getByText('Davet hazır')).toBeVisible({ timeout: 15000 });
  const d = await db(page);
  expect(d.tables.site_residents.map((r) => [r.name, r.role]).sort()).toEqual([['Kalan Kiracı', 'kiraci'], ['Yeni Malik', 'malik']]);
  expect(d.tables.site_charges[0].owed_by_period).toBe('p-r1');
});
