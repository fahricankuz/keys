// Dönemi kapat (Aşama 2a): mülk ekranındaki çıkış rehberi adımları gösterir; iade yapılınca "Kiracılığı bitir" tek onayla dönemi kapatır,
// mülk boşalır ve "Önceki kiracılar"da görünür; eski kiracı "Eski kiracılıklarım"dan arşivine ulaşır. Kiracının ✕ düğmesi seçenek sunar.
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, ID, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';
import { readFileSync } from 'node:fs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8315;
let server, errors;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
test.beforeEach(async ({ page }) => {
  errors = watchErrors(page);
  const d = seed();
  d.tables.properties[0].deposit = 60000;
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

test('rehber → kiracılığı bitir → önceki kiracılar; eski kiracı arşivini görür', async ({ page }) => {
  await login(page, '/giris/mulk-sahibi', 'ev@ornek.com');
  await page.goto(url('/uygulama/mulk?pid=p1'));
  await expect(page.getByText('Çıkış süreci').first()).toBeVisible({ timeout: 15000 });
  await expect(page.getByText('1 adım kaldı')).toBeVisible();
  await expect(page.getByText('Depozito iade edildi')).toBeVisible();
  await page.getByRole('button', { name: 'Kiracılığı bitir' }).first().click();
  await expect(page.getByText('Kiracılık bitirilsin mi?')).toBeVisible();
  await page.getByRole('button', { name: 'Kiracılığı bitir' }).last().click();
  await expect(page.getByText('Önceki kiracılar', { exact: true }).first()).toBeVisible({ timeout: 15000 });
  const d = await db(page);
  expect(d.tables.memberships.filter((m) => m.property_id === 'p1' && m.role === 'tenant')).toHaveLength(0);
  expect(d.tables.tenancies).toHaveLength(1);
  expect(d.tables.tenancies[0]).toMatchObject({ ended_on: '2026-11-20', status: 'closed' });
  await expect(page.getByText('1 adım kaldı')).toHaveCount(0);
  // Eski kiracı.
  await login(page, '/giris/kiraci', 'kiraci@ornek.com');
  await page.goto(url('/uygulama/arsiv'));
  await expect(page.getByText('Eski kiracılıklarım').first()).toBeVisible({ timeout: 15000 });
  await page.getByText('Moda Dairesi').first().click();
  await expect(page.getByText('Çıkış ve depozito')).toBeVisible();
  await expect(page.getByText('Boya')).toBeVisible();
  // Arşivi indir: tek ZIP (özet, ödeme listesi).
  const dl = page.waitForEvent('download');
  await page.getByRole('button', { name: 'Arşivi indir' }).click();
  const file = await dl;
  expect(file.suggestedFilename()).toMatch(/^anahtar-arsiv-.*\.zip$/);
  const { unzipSync, strFromU8 } = await import('../app/node_modules/fflate/esm/index.mjs');
  const z = unzipSync(new Uint8Array(readFileSync(await file.path())));
  expect(Object.keys(z)).toEqual(expect.arrayContaining(['ozet.html', 'odemeler.xlsx']));
  expect(strFromU8(z['ozet.html'])).toContain('Boya');
});

test('kiracının ✕ düğmesi doğrudan silmez: seçenek sunar', async ({ page }) => {
  await page.addInitScript(() => {
    const d = JSON.parse(localStorage.getItem('__fakedb'));
    if (d.__x) return; d.__x = 1; d.tables.property_shared[0].move_out = null; localStorage.setItem('__fakedb', JSON.stringify(d));
  });
  await login(page, '/giris/mulk-sahibi', 'ev@ornek.com');
  await page.goto(url('/uygulama/mulk?pid=p1'));
  await page.getByRole('button', { name: /kiracısını çıkar/ }).first().click();
  await expect(page.getByRole('button', { name: 'Çıkış sürecini başlat (önerilen)' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Kiracılığı hemen bitir' })).toBeVisible();
  await page.getByRole('button', { name: 'Vazgeç' }).last().click();
  expect((await db(page)).tables.memberships.filter((m) => m.role === 'tenant')).toHaveLength(1);
});
