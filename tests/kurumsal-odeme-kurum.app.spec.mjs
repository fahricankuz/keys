// Kurumsal ödeme kuruma bağlı: yönetici Kurumlar → "Ödeme iste" ile master yöneticiye istek açar (tutar sözleşme bedelinden dolar,
// açıklama kodu kurumun kodu); Hesaplar'da kurum yöneticisinin satırında "Mülke bağlanmadı" yazmaz, "Kurum" kutusu görünür.
// Master yönetici ana ekranda "Ödeme bekliyor" kartını görür, dekont yükler; ödendi denince kart kaybolur ve sözleşme uzar.
import { pickDate } from './tarih-yardimci.mjs';
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist, ID, pickRole } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8313;
const PNG = { name: 'dekont.png', mimeType: 'image/png', buffer: Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==', 'base64') };
let server, errors;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
test.beforeEach(async ({ page }) => {
  errors = watchErrors(page);
  const d = seed(), at = new Date().toISOString();
  d.tables.organizations = [{ id: 'o1', name: 'Örnek Emlak', sector: 'emlak', modules: [], status: 'active', units: 12, contract_until: '2026-01-31',
    billing: { monthly_fee: 500 }, pay_code: 'KOD234', created_at: at }];
  d.tables.org_roles = [];
  d.tables.org_members = [{ org_id: 'o1', user_id: ID.landlord, role_id: null, is_master: true, created_at: at }];
  d.tables.pay_accounts = [{ id: 'pa1', bank: 'Örnek Bank', holder: 'Anahtar A.Ş.', iban: 'TR' + '0'.repeat(24), note: '', is_default: true, created_at: at }];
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
}

test('yönetici kurumdan ödeme ister; müşteri kartı görür, dekont yükler; ödendi denince kart kaybolur', async ({ page }) => {
  await login(page, '/giris/yonetici', 'admin@ornek.com');
  await expect(page).toHaveURL(/\/admin$/);
  await page.getByRole('button', { name: 'Kurumlar', exact: true }).first().click();
  await expect(page.getByText('Açıklama kodu KOD234 · Henüz ödeme isteği yok')).toBeVisible();
  await page.getByRole('button', { name: 'Ödeme iste' }).click();
  await expect(page.getByLabel('Tutar (₺)')).toHaveValue('500');
  await expect(page.getByLabel('Birim sayısı')).toHaveValue('12');
  await page.getByLabel('Dönem (YYYY-AA)').fill('2026-12');
  await pickDate(page, 'Son ödeme', '2026-12-10');
  await page.getByRole('button', { name: 'İsteği gönder' }).click();
  await expect(page.getByText(/e-postayla gönderildi \(KOD234\)/)).toBeVisible();
  let d = await db(page);
  expect(d.tables.corp_payments[0]).toMatchObject({ user_id: ID.landlord, org_id: 'o1', amount: 500, period: '2026-12-01', status: 'pending' });
  expect(d.tables.mail_outbox.at(-1).data.ref).toBe('KOD234');

  // Hesaplar: kurum yöneticisinin satırında kurum ve rol; "Kurum" kutusu ve "Kurumda aç".
  await page.getByRole('button', { name: 'Hesaplar', exact: true }).first().click();
  await page.getByRole('button', { name: /^Ayşe Mülk,/ }).first().click();
  await expect(page.getByText('Örnek Emlak · Master yönetici').first()).toBeVisible();
  await expect(page.getByText(/Ödeme bekliyor · ₺500/)).toBeVisible();
  await page.getByRole('button', { name: 'Kurumda aç' }).click();
  await expect(page.getByRole('button', { name: 'Tüm kurumları göster' })).toBeVisible();

  // Müşteri: uygulama açılınca pencere; alıcı, IBAN, tutar ve kod kopyalanır; dekont isteğe bağlı.
  await login(page, '/giris/mulk-sahibi', 'ev@ornek.com');
  await pickRole(page);
  const pop = page.getByRole('alert', { name: 'Ödeme bekliyor' });
  await expect(pop).toBeVisible({ timeout: 15000 });
  for (const x of ['Alıcı', 'IBAN', 'Tutar']) await expect(pop.getByRole('button', { name: x + ' kopyala' })).toBeVisible();
  await expect(pop.getByRole('button', { name: 'Açıklama kodu kopyala' })).toContainText('KOD234');
  await expect(pop.getByText('Açıklamaya kodu yazdıysanız dekont gerekmez; ödemeniz kendiliğinden tanınır.')).toBeVisible();
  // "Daha sonra": pencere kapanır, şerit kalır; şeride dokununca yine açılır.
  await pop.getByRole('button', { name: 'Daha sonra' }).click();
  await expect(pop).toHaveCount(0);
  await page.getByRole('button', { name: 'Ödeme bilgilerini göster' }).click();
  await expect(pop).toBeVisible();
  const chooser = page.waitForEvent('filechooser');
  await pop.getByRole('button', { name: 'Dekont yükle (isteğe bağlı)' }).click();
  await (await chooser).setFiles(PNG);
  await expect(pop.getByText('Dekont alındı; ödeme onaylanınca paketiniz tanımlanır.')).toBeVisible();
  d = await db(page);
  expect(d.tables.corp_payments[0].receipt.path).toMatch(new RegExp('^odeme-' + ID.landlord + '/'));
  // Dekont pencereyi kaldırmaz: bildirime dokununca (/uygulama?odeme=…) yine açılır.
  await page.goto(url('/uygulama?odeme=' + d.tables.corp_payments[0].id));
  await expect(pop).toBeVisible({ timeout: 15000 });

  // Yönetici: dekontu görür, "Ödeme alındı"; müşteride kart kaybolur, sözleşme dönem sonuna uzar.
  await login(page, '/giris/yonetici', 'admin@ornek.com');
  await page.getByRole('button', { name: 'Kurumsal ödeme', exact: true }).first().click();
  await expect(page.getByRole('button', { name: 'Dekontu gör' })).toBeVisible();
  await page.getByRole('button', { name: 'Ödeme alındı' }).click();
  await expect.poll(async () => (await db(page)).tables.corp_payments[0].status).toBe('paid');
  expect((await db(page)).tables.organizations[0].contract_until).toBe('2026-12-31');
  await login(page, '/giris/mulk-sahibi', 'ev@ornek.com');
  await pickRole(page);
  await expect(page).toHaveURL(/\/uygulama/);
  await page.waitForTimeout(2000);
  await expect(page.getByRole('alert', { name: 'Ödeme bekliyor' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Ödeme bilgilerini göster' })).toHaveCount(0);
});

test('yönetici ekstre yükler: açıklama kodlu havale bekleyen istekle kesin eşleşir, onaylanınca ödendi olur; ikinci yüklemede tekrar yok', async ({ page }) => {
  await page.addInitScript(() => {
    const d = JSON.parse(localStorage.getItem('__fakedb'));
    d.tables.corp_payments = d.tables.corp_payments || [];
    if (!d.tables.corp_payments.length) d.tables.corp_payments.push({ id: 'cp9', user_id: '00000000-0000-4000-8000-00000000000a', org_id: 'o1', method: 'havale', plan: 'kurumsal',
      units: 12, sector: 'emlak', amount: 500, ref: 'ANH-BBBBBB', status: 'pending', period: '2026-12-01', due_on: '2026-12-10',
      account: { bank: 'Örnek Bank', holder: 'Anahtar A.Ş.', iban: 'TR' + '0'.repeat(24) }, created_at: new Date().toISOString() });
    localStorage.setItem('__fakedb', JSON.stringify(d));
  });
  await login(page, '/giris/yonetici', 'admin@ornek.com');
  await page.getByRole('button', { name: 'Kurumsal ödeme', exact: true }).first().click();
  const csv = ['T. GARANTİ BANKASI A.Ş.', '', 'Tarih;Açıklama;Etiket;Tutar;Bakiye;Dekont No',
    ['03/12/2026', 'ORNEK EMLAK LTD KOD234', 'Para Transferi', '500', '0', '1'].join(';'),
    ['03/12/2026', 'BILINMEYEN GONDEREN', 'Para Transferi', '750', '0', '2'].join(';')].join('\n');
  const upload = async () => {
    const pick = page.waitForEvent('filechooser');
    await page.getByRole('button', { name: /^(Ekstre yükle|Ekstre ekle)$/ }).click();
    await (await pick).setFiles([{ name: 'ekstre.csv', mimeType: 'text/csv', buffer: Buffer.from(csv, 'utf8') }]);
  };
  await upload();
  await expect(page.getByText(/1 kesin · 0 öneri · 1 eşleşmeyen/)).toBeVisible();
  await expect(page.getByRole('checkbox', { name: /Örnek Emlak · ANH-BBBBBB/ })).toBeVisible();
  await page.getByRole('button', { name: 'Seçilenleri onayla (1)' }).click();
  await expect(page.getByText('İşlendi')).toBeVisible();
  const d = await db(page);
  expect(d.tables.corp_payments[0]).toMatchObject({ status: 'paid', provider_ref: expect.stringMatching(/^ekstre:/) });
  expect(d.tables.corp_bank_txns).toHaveLength(1);
  expect(d.tables.organizations[0].contract_until).toBe('2026-12-31');
  await page.reload();
  await page.getByRole('button', { name: 'Kurumsal ödeme', exact: true }).first().click();
  await upload();
  await expect(page.getByText(/1 daha önce işlenmiş/)).toBeVisible();
});

test('bireysel paket isteği müşteri kartında görünmez', async ({ page }) => {
  await page.addInitScript(() => {
    const d = JSON.parse(localStorage.getItem('__fakedb'));
    d.tables.corp_payments = d.tables.corp_payments || [];
    if (!d.tables.corp_payments.length) d.tables.corp_payments.push({ id: 'cp1', user_id: '00000000-0000-4000-8000-00000000000a', org_id: null, method: 'havale', plan: 'tek', units: 1,
      amount: 100, ref: 'ANH-AAAAAA', status: 'pending', account: { bank: 'B', holder: 'H', iban: 'TR' + '0'.repeat(24) }, created_at: new Date().toISOString() });
    localStorage.setItem('__fakedb', JSON.stringify(d));
  });
  await login(page, '/giris/mulk-sahibi', 'ev@ornek.com');
  await pickRole(page);
  await expect(page).toHaveURL(/\/uygulama/);
  await page.waitForTimeout(2000);
  await expect(page.getByText('Ödeme bekliyor', { exact: true })).toHaveCount(0);
});

test('ekstreden kira tahsilatı: Başlangıç denemesinde kilitli görünür ve paketleri açar; normal denemede açık', async ({ page }) => {
  await page.addInitScript(() => {
    if (localStorage.getItem('__ekstre_kilit')) return;
    const d = JSON.parse(localStorage.getItem('__fakedb'));
    d.tables.org_members = [];
    const p = d.tables.profiles.find((x) => x.id === '00000000-0000-4000-8000-00000000000a');
    p.settings = { ...(p.settings || {}), planChoice: { plan: 'tek', units: 1, yearly: false } };
    localStorage.setItem('__fakedb', JSON.stringify(d)); localStorage.setItem('__ekstre_kilit', '1');
  });
  await login(page, '/giris/mulk-sahibi', 'ev@ornek.com');
  await pickRole(page);
  await expect(page.getByText('🔒 Profesyonel pakette')).toBeVisible({ timeout: 15000 });
  await expect(page.getByRole('button', { name: 'Ekstre yükle' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Paketleri gör' }).first()).toBeVisible();
  // Seçim Profesyonel olunca açılır.
  await page.evaluate(() => {
    const d = JSON.parse(localStorage.getItem('__fakedb'));
    d.tables.profiles.find((x) => x.id === '00000000-0000-4000-8000-00000000000a').settings.planChoice.plan = 'bes';
    localStorage.setItem('__fakedb', JSON.stringify(d));
  });
  await page.goto(url('/uygulama'));
  await expect(page.getByRole('button', { name: 'Ekstre yükle' })).toBeVisible({ timeout: 15000 });
  await expect(page.getByText('🔒 Profesyonel pakette')).toHaveCount(0);
});
