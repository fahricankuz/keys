// Gönderim kuyruğu e-postaları (supabase/functions/mail-send/template.ts): hesap silindi, ekibe paket seçimi, kurum daveti.
import { test, expect } from '@playwright/test';
import { renderOutbox } from '../supabase/functions/mail-send/template.ts';

const app = 'https://anahtar.io';

test('hesap silindi: kendisi sildi ve yönetici sildi (gerekçeyle) metinleri; destek adresi; koyu bantta koyu logo', () => {
  const self = renderOutbox({ kind: 'account_deleted', data: { name: 'Ayşe Yılmaz', by: 'self' } }, app);
  expect(self.subject).toBe('anahtar hesabın silindi');
  expect(self.html).toContain('Merhaba Ayşe,');
  expect(self.html).toContain('Talebin üzerine anahtar hesabın silindi.');
  expect(self.html).not.toContain('Gerekçe');
  expect(self.html).toContain('info@anahtar.io');
  expect(self.html).toContain('anahtar-logo-mail-koyu.png');
  expect(self.html).toMatch(/bgcolor="#1D1A19"[^>]*>\s*<img src="[^"]*koyu\.png"/);
  const adm = renderOutbox({ kind: 'account_deleted', data: { name: 'Ali', by: 'admin', reason: 'Sahte hesap' } }, app);
  expect(adm.html).toContain('askıya alındıktan sonra silindi');
  expect(adm.html).toContain('Gerekçe');
  expect(adm.html).toContain('Sahte hesap');
  expect(adm.text).toContain('Gerekçe: Sahte hesap');
  const en = renderOutbox({ kind: 'account_deleted', lang: 'en', data: { name: 'Ayse', by: 'self' } }, app);
  expect(en.subject).toBe('Your anahtar account has been deleted');
  expect(en.html).toContain('Hi Ayse,');
  expect(en.html).toContain('lang="en"');
});

test('ekibe paket seçimi: konu, tablo ve yönetici paneli bağlantısı', () => {
  const m = renderOutbox({ kind: 'plan_choice', data: { name: 'Ayşe Mülk', email: 'ayse@ornek.com', plan: 'bes', units: '4', yearly: true } }, app + '/');
  expect(m.subject).toBe('Yeni paket seçimi: Ayşe Mülk → Profesyonel · 4 mülk');
  expect(m.html).toContain('ayse@ornek.com');
  expect(m.html).toContain('Yıllık');
  expect(m.html).toContain('href="https://anahtar.io/admin"');
  expect(m.html).toContain('Henüz ödeme yapılmadı');
  expect(renderOutbox({ kind: 'plan_choice', data: { name: 'B', plan: 'tek', units: '1', yearly: false } }, app).html).toContain('Aylık');
});

test('kurum yöneticisi daveti: kurum adı, kod ve kayıt bağlantısı (kod adrese güvenli yazılır)', () => {
  const m = renderOutbox({ kind: 'org_master_invite', data: { org: 'Örnek AVM', code: 'ABC123' } }, app);
  expect(m.subject).toBe('Örnek AVM için anahtar yönetici davetin');
  expect(m.html).toContain('href="https://anahtar.io/katil?kod=ABC123"');
  expect(m.html).toContain('ABC123');
  expect(m.text).toContain('Daveti kabul et: https://anahtar.io/katil?kod=ABC123');
  const en = renderOutbox({ kind: 'org_master_invite', lang: 'en', data: { org: 'X', code: 'Z9' } }, app);
  expect(en.html).toContain('Accept the invitation');
});

test('kullanıcı metni HTML olarak yorumlanmaz; bilinmeyen tür gönderilmez', () => {
  const m = renderOutbox({ kind: 'account_deleted', data: { name: '<script>alert(1)</script>', by: 'admin', reason: '"><img src=x onerror=1>' } }, app);
  expect(m.html).not.toContain('<script>');
  expect(m.html).not.toContain('<img src=x');
  expect(m.html).toContain('&lt;img src=x');
  expect(renderOutbox({ kind: 'garip', data: {} }, app)).toBeNull();
});

test('havale_bilgi: tutar, ödeme kodu, banka ve IBAN (dörtlü gruplu); kaçış', () => {
  const m = renderOutbox({ kind: 'havale_bilgi', data: { name: 'Ayşe Mülk', plan: 'kurumsal', units: 20, amount: 12000, ref: 'ANH-7K3P0A',
    bank: 'Örnek <Bank>', holder: 'Anahtar A.Ş.', iban: 'TR' + '1'.repeat(24), note: 'Açıklamaya kodu yazın.' } });
  expect(m.subject).toContain('ANH-7K3P0A');
  expect(m.text).toContain('Merhaba Ayşe');
  expect(m.text).toMatch(/12\.000,00/);
  expect(m.text).toContain('TR11 1111');
  expect(m.html).toContain('Örnek &lt;Bank&gt;');
  expect(m.text).toContain('Kurumsal paketin (20 mülk)');
});

test('aidat_ozet: daire daire durum, kiracı öder notu, borç ve toplam; Sitem bağlantısı', () => {
  const m = renderOutbox({ kind: 'aidat_ozet', data: { name: 'Ayşe Mülk', month: '2026-11', units: [
    { org: 'Dalyan Sitesi', unit: 'A Blok No 5', payer: 'kiraci', status: 'open', due: 2500 },
    { org: 'Dalyan Sitesi', unit: 'A Blok No 6', payer: 'malik', status: 'paid', due: 0 }] } }, 'https://anahtar.io');
  expect(m.subject).toContain('Kasım 2026');
  expect(m.text).toContain('A Blok No 5: ödenmedi (kiracı öder) · borç');
  expect(m.text).toContain('A Blok No 6: ödendi');
  expect(m.text).toMatch(/Toplam ödenmemiş: ₺2\.500/);
  expect(m.html).toContain('https://anahtar.io/uygulama/sitem');
});


test('duyuru: tür rozeti, selam, metin, düğme bağlantısı ve alıcıya özel abonelik iptali; İngilizce', () => {
  const m = renderOutbox({ kind: 'duyuru', data: { kind: 'feature', name: 'Ayşe Mülk', title: 'Konsolide raporlar geldi', body: 'Tüm mülklerinin <b>net</b> geliri.',
    cta: 'Rapora git', url: '/uygulama/rapor', token: 'abc-123' } }, 'https://anahtar.io');
  expect(m.subject).toBe('Konsolide raporlar geldi');
  expect(m.html).toContain('Yeni özellik');
  expect(m.html).toContain('Merhaba Ayşe,');
  expect(m.html).toContain('&lt;b&gt;net&lt;/b&gt;');
  expect(m.html).toContain('href="https://anahtar.io/uygulama/rapor"');
  expect(m.html).toContain('https://anahtar.io/duyuru-iptal?t=abc-123');
  expect(m.text).toContain('Duyuru e-postalarını alma: https://anahtar.io/duyuru-iptal?t=abc-123');
  const en = renderOutbox({ kind: 'duyuru', lang: 'en', data: { kind: 'maintenance', title: 'Planned maintenance', body: 'x', token: 't' } }, 'https://anahtar.io');
  expect(en.html).toContain('Maintenance');
  expect(en.html).toContain('Unsubscribe from announcements');
  expect(en.html).not.toContain('Rapora git');
});

test('kira_karnesi (Anahtar Kullanıcı Özeti): dönem, onaylı ödeme, zamanında sayısı, depozito, bağlantı, sabit uyarı; puan ve doğrulama kodu yok; İngilizce', () => {
  const data = { name: 'Mehmet Kiracı', property: 'Moda <b>Dairesi</b>', code: 'AB12CD34EF', started_on: '2025-01-01', ended_on: '2025-06-30', months: 4, on_time: 2,
    on_time_rate: 50, avg_delay: 6, deposit: { status: 'kesinti', taken: 60000, refunded: 58000, deducted: 2000 } };
  const m = renderOutbox({ kind: 'kira_karnesi', data }, app);
  expect(m.subject).toBe('Anahtar Kullanıcı Özetin hazır · Moda <b>Dairesi</b>');
  for (const s of ['Merhaba Mehmet,', 'Moda &lt;b&gt;Dairesi&lt;/b&gt; kiracılığın sona erdi', '01.01.2025 – 30.06.2025', '2/4', '₺58.000 iade edildi, ₺2.000 kesinti',
    'https://anahtar.io/belge?kod=AB12CD34EF', 'resmi belge değildir ve anahtar tarafından doğrulanmaz']) expect(m.html, s).toContain(s);
  for (const s of ['%50', '6 gün', 'Doğrulama kodu', 'Ortalama gecikme']) expect(m.html, s).not.toContain(s);
  expect(m.html).not.toContain('<b>Dairesi');
  expect(m.text).toContain('Özeti aç: https://anahtar.io/belge?kod=AB12CD34EF');
  expect(renderOutbox({ kind: 'kira_karnesi', data: { ...data, deposit: { status: 'kayit_yok' } } }, app).html).toContain('İade kaydı yok');
  expect(renderOutbox({ kind: 'kira_karnesi', data: { ...data, deposit: { status: 'yok' } } }, app).html).toContain('Depozito alınmamış');
  const en = renderOutbox({ kind: 'kira_karnesi', lang: 'en', data }, app);
  expect(en.subject).toBe('Your Anahtar User Summary is ready · Moda <b>Dairesi</b>');
  for (const s of ['Hi Mehmet,', '2/4', 'Open summary', 'not an official document']) expect(en.html, s).toContain(s);
  expect(en.html).not.toContain('50%');
  // Kod adrese güvenli yazılır.
  expect(renderOutbox({ kind: 'kira_karnesi', data: { ...data, code: 'AB"><x' } }, app).html).toContain('belge?kod=ABx');
});
