// CRM → Gelen kutusu (WhatsApp): gelen mesaj okunmamış sayısıyla görünür, açılınca okundu olur; 24 saat içinde serbest yanıt gider;
// kişi yazmadıysa yalnız şablon; gelen yanıt kişi notuna eklenir; WhatsApp izni işaretlenir; toplu şablon yalnız izinli kişilere gider;
// bağlantı kurulmamışsa anlaşılır uyarı. Meta'ya gidilmez: sahte backend whatsapp fonksiyonunu taklit eder.
import { test, expect } from '@playwright/test';
import { serveDist, seed, PW, ensureDist } from './app-helpers.mjs';
import { watchErrors } from './helpers.mjs';

const DIST = new URL('../app/dist-fake', import.meta.url).pathname;
const PORT = 8276;
let server, errors;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { test.setTimeout(300_000); await ensureDist(DIST); server = await serveDist(DIST, PORT); });
test.afterAll(() => server && server.close());
const iso = (msAgo = 0) => new Date(Date.now() - msAgo).toISOString();
const lead = (id, name, phone, o = {}) => ({ id, name, phone, email: '', company: name + ' Sitesi', sector: 'site', plan: 'bes', units: 3, stage: 'yeni', source: 'web', wa_consent_at: null, wa_stop_at: null, created_at: iso(), updated_at: iso(), ...o });

async function start(page, { messages = [], leads, extra = {} } = {}) {
  errors = watchErrors(page);
  const d = seed();
  d.tables.crm_leads = leads || [lead('l-selin', 'Selin Yılmaz', '05320000001'), lead('l-ali', 'Ali Kaya', '05320000002', { wa_consent_at: iso(864e5) }), lead('l-veli', 'Veli Demir', '05320000003', { wa_consent_at: iso(864e5), wa_stop_at: iso(3600e3) })];
  d.tables.wa_messages = messages;
  Object.assign(d, extra);
  await page.addInitScript((x) => { if (!localStorage.getItem('__fakedb')) localStorage.setItem('__fakedb', JSON.stringify(x)); }, d);
  await page.goto(`http://localhost:${PORT}/giris/yonetici`);
  await page.getByLabel('E-posta').fill('admin@ornek.com');
  await page.getByLabel('Şifre', { exact: true }).fill(PW);
  await page.getByRole('button', { name: 'Giriş yap' }).click();
  await page.getByRole('button', { name: 'CRM', exact: true }).first().click();
}
const db = (page, table) => page.evaluate((t) => JSON.parse(localStorage.getItem('__fakedb')).tables[t], table);
test.afterEach(() => { expect(errors).toEqual([]); });

test('gelen mesaj okunmamış sayısıyla görünür; konuşma açılınca okundu olur; 24 saat içinde yanıt gider; yanıt nota eklenir', async ({ page }) => {
  await start(page, { messages: [
    { id: 'm1', lead_id: 'l-selin', wa_id: '905320000001', direction: 'in', kind: 'text', body: 'Merhaba, demo istiyoruz', status: 'received', created_at: iso(600e3), read_at: null, sender_name: 'Selin' },
    { id: 'm2', lead_id: null, wa_id: '905559998877', direction: 'in', kind: 'text', body: 'Fiyat nedir?', status: 'received', created_at: iso(1800e3), read_at: null, sender_name: 'Bilinmeyen Kişi' }
  ] });
  await expect(page.getByRole('button', { name: /^Gelen kutusu · 2$/ })).toBeVisible();          // okunmamış sayısı sekmede
  await page.getByRole('button', { name: /^Gelen kutusu/ }).click();
  await expect(page.getByRole('button', { name: 'Selin Yılmaz konuşmasını aç' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Bilinmeyen Kişi konuşmasını aç' })).toBeVisible();   // kişi olarak kayıtlı değil: profil adı
  await page.getByRole('button', { name: 'Selin Yılmaz konuşmasını aç' }).click();
  await expect(page.getByText('Merhaba, demo istiyoruz').first()).toBeVisible();
  await expect.poll(async () => (await db(page, 'wa_messages')).find((m) => m.id === 'm1').read_at).not.toBeNull();
  expect((await db(page, 'wa_messages')).find((m) => m.id === 'm2').read_at).toBeNull();
  // Yanıt: kişi 10 dakika önce yazdı, serbest metin açık
  await page.getByLabel('Yanıt').fill('Merhaba Selin, yarın 11:00 uygun mu?');
  await page.getByRole('button', { name: 'Gönder', exact: true }).click();
  await expect(page.getByText('Merhaba Selin, yarın 11:00 uygun mu?').first()).toBeVisible();
  const out = (await db(page, 'wa_messages')).filter((m) => m.direction === 'out');
  expect(out).toHaveLength(1);
  expect(out[0]).toMatchObject({ wa_id: '905320000001', lead_id: 'l-selin', kind: 'text' });
  // Gelen yanıt kişinin notuna eklenir
  await page.getByRole('button', { name: 'Nota ekle' }).first().click();
  await expect(page.getByText('Nota eklendi.')).toBeVisible();
  const notes = await db(page, 'crm_notes');
  expect(notes.map((n) => n.note)).toEqual(['WhatsApp: Merhaba, demo istiyoruz']);
  expect(notes[0].lead_id).toBe('l-selin');
});

test('kişi son 24 saatte yazmadıysa serbest metin kapalı, şablon açık; şablon değişkenleri kişiden dolar ve gönderilir', async ({ page }) => {
  await start(page, { messages: [{ id: 'm1', lead_id: 'l-selin', wa_id: '905320000001', direction: 'in', kind: 'text', body: 'Eski mesaj', status: 'received', created_at: iso(30 * 3600e3), read_at: iso(), sender_name: '' }] });
  await page.getByRole('button', { name: 'Selin Yılmaz kişisini aç' }).click();
  await page.getByRole('button', { name: 'WhatsApp', exact: true }).click();
  await expect(page.getByText('Eski mesaj')).toBeVisible();
  await expect(page.getByLabel('Yanıt')).toHaveCount(0);
  await expect(page.getByRole('textbox', { name: 'Değişken 1' })).toHaveValue('Selin');
  await expect(page.getByRole('textbox', { name: 'Değişken 2' })).toHaveValue('Selin Yılmaz Sitesi');
  await page.getByRole('button', { name: 'Şablonu gönder' }).click();
  await expect(page.getByText('Şablon gönderildi.')).toBeVisible();
  const out = (await db(page, 'wa_messages')).filter((m) => m.direction === 'out');
  expect(out).toHaveLength(1);
  expect(out[0]).toMatchObject({ kind: 'template', template: 'tanitim', lead_id: 'l-selin', body: 'Merhaba Selin, Selin Yılmaz Sitesi için anahtar tanıtımı.' });
  await page.getByRole('button', { name: 'Mesaj yaz', exact: true }).click();
  await expect(page.getByText(/serbest metin gönderilemez/)).toBeVisible();
});

test('WhatsApp izni kişi formundan işaretlenir ve kaydedilir', async ({ page }) => {
  await start(page);
  await page.getByRole('button', { name: 'Selin Yılmaz kişisini aç' }).click();
  await page.getByRole('button', { name: 'Bilgiler', exact: true }).click();
  await page.getByRole('button', { name: 'İzin var', exact: true }).click();
  await page.getByRole('button', { name: 'Kaydet', exact: true }).click();
  await expect.poll(async () => (await db(page, 'crm_leads')).find((l) => l.id === 'l-selin').wa_consent_at).not.toBeNull();
  await page.getByRole('button', { name: 'Veli Demir kişisini aç' }).click();
  await page.getByRole('button', { name: 'Bilgiler', exact: true }).click();
  await expect(page.getByText(/vazgeçti \(DUR\)/)).toBeVisible();
});

test('toplu şablon: yalnız izinli ve vazgeçmemiş kişiler listelenir; onaydan sonra seçilenlere gider', async ({ page }) => {
  await start(page);
  await page.getByRole('button', { name: /^Gelen kutusu/ }).click();
  await page.getByRole('button', { name: 'Toplu şablon', exact: true }).click();
  await expect(page.getByRole('button', { name: 'Ali Kaya alıcısını seç' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Selin Yılmaz alıcısını seç' })).toHaveCount(0);    // izin yok
  await expect(page.getByRole('button', { name: 'Veli Demir alıcısını seç' })).toHaveCount(0);      // vazgeçti
  await expect(page.getByText(/2 açık kişi için WhatsApp izni işaretli değil/)).toBeVisible();
  await expect(page.getByRole('button', { name: 'Gönder', exact: true })).toBeDisabled();
  await page.getByRole('button', { name: 'Hepsini seç' }).click();
  page.once('dialog', (dg) => dg.accept());
  await page.getByRole('button', { name: 'Gönder', exact: true }).click();
  await expect(page.getByText(/1 kişiye gönderildi/)).toBeVisible();
  const out = (await db(page, 'wa_messages')).filter((m) => m.direction === 'out');
  expect(out.map((m) => m.lead_id)).toEqual(['l-ali']);
});

test('WhatsApp bağlantısı kurulmamışsa şablon alanında anlaşılır uyarı çıkar', async ({ page }) => {
  await start(page, { extra: { waConfigured: false } });
  await page.getByRole('button', { name: 'Selin Yılmaz kişisini aç' }).click();
  await page.getByRole('button', { name: 'WhatsApp', exact: true }).click();
  await expect(page.getByText('WhatsApp bağlantısı henüz kurulmadı.')).toBeVisible();
  expect(await db(page, 'wa_messages')).toHaveLength(0);
});
