// Kiracılık dönemi (Aşama 1a): mülk sahibi belge listesinde belgenin kapsamını görür ve değiştirir
// ("Bu kiracılık dönemine ait" ↔ "Mülke ait · tüm kiracılar görür"); kiracı bu düğmeyi görmez.
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, ID, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8314;
let server, errors;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
test.beforeEach(async ({ page }) => {
  errors = watchErrors(page);
  const d = seed();
  d.tables.documents = [{ id: 'd1', property_id: 'p1', cat: 'Kira sözleşmesi', name: 'Sözleşme', path: null, uploaded_on: '2026-01-05', until: null, note: '', uploaded_by: ID.landlord, tenancy_id: 'acik-donem' }];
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

test('mülk sahibi belgeyi mülke ait yapar ve geri döneme bağlar; kiracı düğmeyi görmez', async ({ page }) => {
  await login(page, '/giris/mulk-sahibi', 'ev@ornek.com');
  await page.goto(url('/uygulama/mulk?pid=p1&sub=belge'));
  const btn = page.getByRole('button', { name: 'Bu kiracılık dönemine ait. Mülke ait yap' });
  await expect(btn).toBeVisible({ timeout: 15000 });
  await btn.click();
  await expect(page.getByText('Mülke ait · tüm kiracılar görür')).toBeVisible();
  expect((await db(page)).tables.documents[0].tenancy_id).toBeNull();
  await page.getByRole('button', { name: 'Mülke ait: sonraki kiracılar da görür. Bu döneme bağla' }).click();
  await expect(page.getByText('Bu kiracılık dönemine ait')).toBeVisible();
  expect((await db(page)).tables.documents[0].tenancy_id).toBe('acik-donem');
  await login(page, '/giris/kiraci', 'kiraci@ornek.com');
  await page.goto(url('/uygulama/belgeler'));
  await expect(page.getByText('Sözleşme').first()).toBeVisible({ timeout: 15000 });
  await expect(page.getByText('Bu kiracılık dönemine ait')).toHaveCount(0);
});
