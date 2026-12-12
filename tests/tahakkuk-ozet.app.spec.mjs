// Tahakkuk düzenleme ve Anahtar Kullanıcı Özeti (ekran): yönetim yazılmış kaydın tutarını ve vadesini "Düzenle" ile değiştirir (ay ortası
// sözleşmede gün oranlı kira); konutta "Ek ödeme iste" son ödeme tarihini sitenin aidat gününden alır; ticari kiracı Ödemeler'de onaylı
// kira ödemelerinin özetini görür (sabit uyarı, doğrulama kodu ve puan yok).
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, ID, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8337;
let server, errors;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
test.beforeEach(({ page }) => { errors = watchErrors(page); });
test.afterEach(() => { expect(errors).toEqual([]); });
const url = (p) => `http://localhost:${PORT}${p}`;
const db = (page) => page.evaluate(() => JSON.parse(localStorage.getItem('__fakedb')).tables);
/** Tarayıcı Europe/Istanbul saatinde çalışır (playwright.config). */
const month = new Intl.DateTimeFormat('en-CA', { timeZone: 'Europe/Istanbul' }).format(new Date()).slice(0, 7);
const prev = (() => { const [y, m] = month.split('-').map(Number); return m === 1 ? (y - 1) + '-12' : y + '-' + String(m - 1).padStart(2, '0'); })();

function data(sector) {
  const d = seed();
  const at = new Date().toISOString();
  const avm = sector === 'avm';
  d.tables.organizations = [{ id: 'o1', name: avm ? 'Kordon AVM' : 'Çınar Sitesi', sector, modules: avm ? ['kira', 'ortak_gider', 'rapor'] : ['aidat'], status: 'active', units: null, created_at: at }];
  d.tables.org_roles = [];
  d.tables.org_members = [{ org_id: 'o1', user_id: ID.landlord, role_id: null, is_master: true, created_at: at }];
  d.tables.memberships = d.tables.memberships.filter((x) => x.user_id !== ID.tenant);
  d.tables.site_units = avm
    ? [{ id: 'u1', org_id: 'o1', block: 'Zemin', no: 'Z-1', area: 200, rent: 31000, currency: 'TRY', payer: 'kiraci', due_day: 5, lease_start: month + '-20', created_at: at }]
    : [{ id: 'u1', org_id: 'o1', block: 'A', no: '1', area: 100, aidat: 1500, payer: 'kiraci', created_at: at },
       { id: 'u2', org_id: 'o1', block: 'A', no: '2', area: 90, aidat: 1500, payer: 'kiraci', created_at: at }];
  d.tables.site_residents = [{ id: 'r1', org_id: 'o1', unit_id: 'u1', user_id: ID.tenant, role: 'kiraci', name: 'Moda Giyim', code: 'S1111111', created_at: at }];
  d.tables.site_auto = avm ? [] : [{ org_id: 'o1', enabled: true, run_day: 1, due_day: 7, rent_due_day: null, start_month: null, last_month: month }];
  d.tables.site_charges = avm ? [
    { id: 'c1', org_id: 'o1', unit_id: 'u1', month, kind: 'kira', title: '', amount: 12000.5, currency: 'TRY', status: 'open', due_on: month + '-05', created_at: at },
    { id: 'c2', org_id: 'o1', unit_id: 'u1', month: prev, kind: 'kira', title: '', amount: 30000, currency: 'TRY', status: 'paid', paid_amount: 30000, due_on: prev + '-05', paid_on: prev + '-04', created_at: at },
    { id: 'c3', org_id: 'o1', unit_id: 'u1', month: prev, kind: 'ortak_gider', title: '', amount: 3000, currency: 'TRY', status: 'paid', paid_amount: 3000, due_on: prev + '-05', paid_on: prev + '-09', created_at: at }
  ] : [];
  return d;
}
async function login(page, d, email) {
  await page.addInitScript((x) => { if (!localStorage.getItem('__fakedb')) localStorage.setItem('__fakedb', JSON.stringify(x)); }, d);
  await page.goto(url(email === 'ev@ornek.com' ? '/giris/mulk-sahibi' : '/giris/kiraci'));
  await page.getByLabel('E-posta').fill(email);
  await page.getByLabel('Şifre', { exact: true }).fill(PW);
  await page.getByRole('button', { name: 'Giriş yap' }).click();
  await pickRole(page);
}

test('AVM: yönetim ödenmemiş kiranın tutarını ve vadesini Düzenle ile değiştirir', async ({ page }) => {
  await login(page, data('avm'), 'ev@ornek.com');
  await expect(page).toHaveURL(/\/uygulama\/site$/);
  await page.goto(url('/uygulama/site/tahakkuk'));
  await expect(page.getByText(/gün oranında yazılır/)).toHaveCount(0);   // form kapalıyken açıklama yok
  await page.getByRole('button', { name: /Z-1 · Kira · ₺12\.001/ }).click();
  await page.getByText('Düzenle', { exact: true }).click();
  await expect(page.getByLabel('Tutar (₺)')).toHaveValue('12.000,5');          // kuruşlu (gün oranlı) tutar doğru görünür
  await page.getByLabel('Tutar (₺)').fill('12.000');
  await page.getByRole('button', { name: 'Kaydet' }).click();
  await expect.poll(async () => (await db(page)).site_charges.find((x) => x.id === 'c1')).toMatchObject({ amount: 12000, due_on: month + '-05', status: 'open' });
  await expect(page.getByText(/₺12\.000/).first()).toBeVisible();
});

test('konut: ek ödemenin son ödeme tarihi sitenin aidat gününden gelir', async ({ page }) => {
  await login(page, data('site'), 'ev@ornek.com');
  await expect(page).toHaveURL(/\/uygulama\/site$/);
  await page.goto(url('/uygulama/site/tahakkuk'));
  await page.getByRole('button', { name: 'Ek ödeme iste' }).click();
  await expect(page.getByRole('button', { name: /^Son ödeme tarihi: / })).toBeVisible();
  await page.getByLabel('Başlık').fill('Çatı onarımı');
  await page.getByLabel('Daire başına tutar (₺)').fill('250');
  await page.getByRole('button', { name: 'Ödemeyi iste' }).click();
  await page.getByRole('button', { name: 'Onayla ve gönder' }).click();
  await expect(page.getByText('2 daireye eklendi.')).toBeVisible();
  expect((await db(page)).site_charges.map((x) => [x.title, x.due_on])).toEqual([['Çatı onarımı', month + '-07'], ['Çatı onarımı', month + '-07']]);
});

test('ticari kiracı: Ödemeler’de onaylı kira ödemelerinin özeti; ortak gider sayılmaz; uyarı var, doğrulama kodu yok', async ({ page }) => {
  await login(page, data('avm'), 'kiraci@ornek.com');
  await page.goto(url('/uygulama/odemeler'));
  await expect(page.getByText('Anahtar Kullanıcı Özeti: 1 onaylı kira ödemesi.')).toBeVisible({ timeout: 15000 });
  await page.getByRole('button', { name: 'Özeti göster' }).click();
  await expect(page.getByText('1/1', { exact: true })).toBeVisible();
  await expect(page.getByText(/yönetimin onayladığı ödeme kayıtlarından otomatik hazırlanır; bilgi amaçlıdır, resmi belge değildir/)).toBeVisible();
  await expect(page.getByText(/Doğrulama kodu|Doğrulandı/)).toHaveCount(0);
});
