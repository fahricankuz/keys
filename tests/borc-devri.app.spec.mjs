// Borç devri (Aşama 5a): yönetim ödenmemiş borcu olan kiracıyı kaldırırken borç listelenir; "eski sakinde kalsın" ya da "yeni sakine geçsin"
// seçilmeden ayrılış kaydedilmez; borcu olmayan kişi eskisi gibi tek onayla kaldırılır.
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, ID, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8318;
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
  d.tables.site_units = [
    { id: 'u1', org_id: 'o1', block: 'A', no: '1', area: 100, share: 1, aidat: 1500, payer: 'kiraci', created_at: at },
    { id: 'u2', org_id: 'o1', block: 'A', no: '2', area: 100, share: 1, aidat: 1500, payer: 'kiraci', created_at: at }
  ];
  d.tables.site_residents = [
    { id: 'r1', org_id: 'o1', unit_id: 'u1', user_id: null, role: 'kiraci', name: 'Borçlu Kiracı', code: 'S1111111', created_at: at },
    { id: 'r2', org_id: 'o1', unit_id: 'u2', user_id: null, role: 'kiraci', name: 'Temiz Kiracı', code: 'S2222222', created_at: at }
  ];
  d.tables.site_charges = [
    { id: 'c1', org_id: 'o1', unit_id: 'u1', month: '2026-10', kind: 'aidat', title: '', amount: 1500, status: 'open', paid_amount: 0, created_at: at },
    { id: 'c2', org_id: 'o1', unit_id: 'u1', month: '2026-11', kind: 'aidat', title: '', amount: 1500, status: 'partial', paid_amount: 500, created_at: at }
  ];
  return d;
}
async function openPerson(page, unit, name) {
  await page.goto(url('/uygulama/site'));
  await page.getByRole('link', { name: 'Daireler', exact: true }).first().click();
  await page.getByRole('button', { name: new RegExp(unit) }).first().click();
  await page.getByText(name, { exact: true }).last().click();
  await expect(page.getByRole('button', { name: 'Kişiyi kaldır' })).toBeVisible({ timeout: 15000 });
}

test('borçlu kiracı: borç listelenir, seçim yapılmadan kaydedilmez; "eski sakinde kalsın" borcu ayrılan sakine bağlar', async ({ page }) => {
  await page.addInitScript((x) => { if (!localStorage.getItem('__fakedb')) localStorage.setItem('__fakedb', JSON.stringify(x)); }, data());
  await page.goto(url('/giris/mulk-sahibi'));
  await page.getByLabel('E-posta').fill('ev@ornek.com');
  await page.getByLabel('Şifre', { exact: true }).fill(PW);
  await page.getByRole('button', { name: 'Giriş yap' }).click();
  await pickRole(page);
  await openPerson(page, 'A Blok No 1', 'Borçlu Kiracı');
  await page.getByRole('button', { name: 'Kişiyi kaldır' }).click();
  await expect(page.getByText('Borçlu Kiracı için ödenmemiş 2 tahakkuk var, toplam ₺2.500.')).toBeVisible();
  const save = page.getByRole('button', { name: 'Ayrılışı kaydet' });
  await expect(save).toBeDisabled();
  await page.getByText('Eski sakinde kalsın', { exact: true }).click();
  await expect(page.getByText(/yeni sakin görmez/)).toBeVisible();
  await expect(save).toBeEnabled();
  await save.click();
  await expect.poll(async () => (await db(page)).tables.site_residents.map((r) => r.id)).toEqual(['r2']);
  const ch = (await db(page)).tables.site_charges;
  expect(ch.every((c) => c.owed_by_period === 'p-r1')).toBe(true);
  // Borcu olmayan kiracı eskisi gibi tek onayla kaldırılır.
  await openPerson(page, 'A Blok No 2', 'Temiz Kiracı');
  await page.getByRole('button', { name: 'Kişiyi kaldır' }).click();
  await expect(page.getByText('Temiz Kiracı kaldırılsın mı?')).toBeVisible();
  await page.getByRole('button', { name: 'Kaldır', exact: true }).last().click();
  await expect.poll(async () => (await db(page)).tables.site_residents.length).toBe(0);
});
