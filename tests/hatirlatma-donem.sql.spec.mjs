// Hatırlatmalarda dönem kuralı (migration hatirlatma_donem): önceki sakinin borcu yeni sakine ve daireyi yeni alan malike bildirilmez,
// borcu üzerinde kalan eski sakine arşiv bağlantısıyla gider; kira / ortak gider kiracıya, aidat ödeyen role gider ve başlık türü yazar.
// Mülk sahibi tarafı: boş mülkte gecikme gitmez, kısmi ödemede kalan hatırlatılır, süresi geçen sözleşme uzar ve kira artış tarihine göre.
// AVM kira artışı: ayın kirası vade günündeki kira; artış sonradan girilirse ödenmemiş otomatik kayıt güncellenir.
import { test, expect } from '@playwright/test';
import { newDb, ID } from './db-helpers.mjs';

const M = '00000000-0000-0000-0000-0000000000d7';
let db, as, q, avm, site;
test.describe.configure({ mode: 'serial' });

async function join(org, unit, role, name, uid) {
  await as(M);
  const [{ id }] = await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, $3, $4) returning id`, [org, unit, role, name]);
  if (uid) {
    const [{ code }] = await q(`select public.site_resident_code($1) code`, [id]);
    await as(uid);
    await q(`select public.accept_site_invite($1)`, [code]);
  }
  await as(null);
  return id;
}
const notes = (uid) => q(`select title, body, url from public.notifications where user_id = $1 order by title`, [uid]);

test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await db.query(`insert into auth.users (id, email, raw_user_meta_data) values ($1, 'yonetim@hatirlatma.com', '{"name":"Yönetim","role":"team"}')`, [M]);
  await as(ID.A);
  [{ admin_org_save: avm }] = await q(`select public.admin_org_save($1)`, [{ name: 'Hatırlatma AVM', sector: 'avm' }]);
  [{ admin_org_save: site }] = await q(`select public.admin_org_save($1)`, [{ name: 'Hatırlatma Sitesi', sector: 'site' }]);
  await q(`select public.admin_org_set_master($1, 'yonetim@hatirlatma.com')`, [avm]);
  await q(`select public.admin_org_set_master($1, 'yonetim@hatirlatma.com')`, [site]);
  await as(null);
});

test('AVM: ayrılan kiracının borcu yeni kiracıya gitmez, eski kiracıya arşiv bağlantısıyla gider; devredilen borç yeni kiracıya gider', async () => {
  await as(M);
  const [{ id: u }] = await q(`insert into public.site_units (org_id, no, area, rent, currency) values ($1, 'H-1', 100, 50000, 'TRY') returning id`, [avm]);
  await as(null);
  const rA = await join(avm, u, 'kiraci', 'Eski Mağaza', ID.T);
  // Bu ayın kaydı (gelecek ayın ödenmemiş kaydını çıkış zaten siler).
  const [{ m }] = await q(`select to_char(now() at time zone 'Europe/Istanbul', 'YYYY-MM') m`);
  await as(M);
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, amount, due_on) values ($1, $2, $3, 'kira', 50000, ($3 || '-05')::date),
    ($1, $2, $3, 'ortak_gider', 4000, ($3 || '-05')::date)`, [avm, u, m]);
  // Kira eski kiracıda kalır; ortak gider sonra yeni kiracıya devredilir.
  await q(`select public.site_tenant_moveout($1, 'eski', '{}')`, [rA]);
  await q(`update public.site_charges set owed_by_period = null, carried = true where unit_id = $1 and kind = 'ortak_gider'`, [u]);
  await as(null);
  await join(avm, u, 'kiraci', 'Yeni Mağaza', ID.X);
  await q(`delete from public.notifications`);
  await q(`select public.site_reminders(($1 || '-10')::date)`, [m]);
  expect((await notes(ID.X)).map((n) => n.title)).toEqual(['H-1: ortak gider gecikti']);   // eski kiracının kirası yeni kiracıya gitmez
  const t = await notes(ID.T);
  expect(t.map((n) => n.title)).toEqual(['H-1: kira gecikti']);
  expect(t[0].url).toMatch(/^\/uygulama\/arsiv\?s=/);
  expect(t[0].body).toContain('50.000');
});

test('AVM: kira ve ortak gider kiracıya, aidat ödeyen role (malik) gider', async () => {
  await as(M);
  const [{ id: u }] = await q(`insert into public.site_units (org_id, no, area, rent, currency, payer) values ($1, 'H-2', 100, 50000, 'TRY', 'malik') returning id`, [avm]);
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, amount, due_on) values ($1, $2, '2026-04', 'kira', 50000, '2026-04-05'),
    ($1, $2, '2026-04', 'aidat', 1000, '2026-04-05')`, [avm, u]);
  await as(null);
  await join(avm, u, 'malik', 'Malik', ID.L2);
  await join(avm, u, 'kiraci', 'Kiracı', ID.L);
  await q(`delete from public.notifications`);
  await q(`select public.site_reminders('2026-04-02')`);
  expect((await notes(ID.L)).map((n) => n.title)).toEqual(['H-2: kira günü yaklaşıyor']);
  expect((await notes(ID.L2)).map((n) => n.title)).toEqual(['H-2: aidat günü yaklaşıyor']);
});

test('konut: daireyi yeni alan malike önceki malikin dönemindeki borç için gecikme gitmez', async () => {
  await as(M);
  const [{ id: u }] = await q(`insert into public.site_units (org_id, block, no, area, aidat) values ($1, 'A', '7', 100, 1500) returning id`, [site]);
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, amount, due_on) values ($1, $2, '2026-05', 'aidat', 1500, '2026-05-05')`, [site, u]);
  await as(null);
  const rOld = await join(site, u, 'malik', 'Eski Malik', ID.T);
  await join(site, u, 'kiraci', 'Kiracı', ID.L2);   // aidatı kiracı öder
  await as(M);
  await q(`select public.site_resident_leave($1, 'eski')`, [rOld]);
  await as(null);
  await join(site, u, 'malik', 'Yeni Malik', ID.X);
  await q(`delete from public.notifications`);
  await q(`select public.site_malik_late('2026-05-12')`);
  await q(`select public.site_reminders('2026-05-10')`);
  expect(await notes(ID.X)).toEqual([]);   // eskiden "kiracı aidatı ödemedi" giderdi
  expect((await notes(ID.L2)).map((n) => n.title)).toEqual([expect.stringMatching(/aidat gecikti$/)]);   // ödeyen kiracı hatırlatma alır
});

test('mülk sahibi: kısmi ödemede kalan hatırlatılır; süresi geçen sözleşme uzar; kira artış tarihine göre; boş mülkte gecikme gitmez', async () => {
  await q(`update public.properties set due_day = 5, start_date = '2020-01-01', contract_end = '2025-12-31', rent = 30000 where id = 'p1'`);
  const run = async (day) => { await q(`delete from public.notifications`); await q(`select public.daily_reminders($1::date)`, [day]); return q(`select user_id, title, body from public.notifications order by title`); };
  // Kısmen ödenmiş Haziran kirası: 5 gün sonra kalanı hatırlatılır.
  await q(`insert into public.payments (property_id, month, kind, status, amount) values ('p1', '2026-06', 'kira', 'partial', 10000)`);
  const late = (await run('2026-06-10')).filter((n) => /gecikti/.test(n.title));
  expect(late.length).toBe(2);
  expect(late[0].body).toContain('kalanı');
  // Sözleşme 2025'te bitmiş görünüyor (yıllık uzar): yaklaşan kira hatırlatması gider; tutar 1 Temmuz artışından sonra yeni kira.
  await q(`insert into public.rent_history (id, property_id, from_date, amount) values ('h1', 'p1', '2020-01-01', 30000), ('h2', 'p1', '2026-07-01', 33000)`);
  const soon = (await run('2026-07-02')).filter((n) => n.title === 'Kira günü yaklaşıyor');
  expect(soon.length).toBe(1);
  expect(soon[0].body).toContain('33.000');
  // Kiracılık kapanınca mülk boş: gecikme gitmez.
  await as(ID.L);
  await q(`select public.tenancy_close('p1', '2026-06-30')`);
  await as(null);
  expect((await run('2026-07-10')).filter((n) => /gecikti/.test(n.title))).toEqual([]);
  // Boş mülkte DASK hatırlatması sürer.
  await q(`update public.properties set dask = '2026-08-09' where id = 'p1'`);
  expect((await run('2026-07-10')).map((n) => n.title)).toEqual(['Moda: DASK yenileme']);
});

test('AVM kira artışı: ay vade günündeki kiradan; artış sonradan girilince ödenmemiş otomatik kira güncellenir, elle değişene dokunulmaz', async () => {
  await as(M);
  const [{ id: u }] = await q(`insert into public.site_units (org_id, no, area, rent, currency, lease_start, due_day) values ($1, 'H-9', 100, 30000, 'TRY', '2025-04-01', 5) returning id`, [avm]);
  const [{ id: u2 }] = await q(`insert into public.site_units (org_id, no, area, rent, currency, lease_start, due_day) values ($1, 'H-10', 100, 30000, 'TRY', '2025-04-01', 5) returning id`, [avm]);
  const [{ id: u3 }] = await q(`insert into public.site_units (org_id, no, area, rent, currency, lease_start, due_day) values ($1, 'H-11', 100, 30000, 'TRY', '2027-04-16', 5) returning id`, [avm]);
  for (const x of [u, u2, u3]) await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, 'kiraci', 'K')`, [avm, x]);
  await q(`insert into public.site_auto (org_id, enabled, run_day, due_day, rent_due_day, start_month) values ($1, true, 1, 10, 5, '2027-04')`, [avm]);
  // Önceden girilmiş, 20 Nisan'dan geçerli artış: 5 Nisan vadeli Nisan kirası eski kiradan.
  await q(`insert into public.site_rent_changes (org_id, unit_id, from_date, old_amount, new_amount) values ($1, $2, '2027-04-20', 30000, 36000)`, [avm, u2]);
  await q(`update public.site_units set rent = 36000 where id = $1`, [u2]);
  await as(null);
  await q(`select public.site_auto_run('2027-03-25')`);
  const apr = async (x) => Number((await q(`select amount from public.site_charges where unit_id = $1 and month = '2027-04' and kind = 'kira'`, [x]))[0].amount);
  expect(await apr(u2)).toBe(30000);
  expect(await apr(u)).toBe(30000);
  // Yıldönümü 1 Nisan'dı, artış 3 Nisan'da girildi: ödenmemiş Nisan kirası yeni kiraya çıkar.
  await as(M);
  await q(`insert into public.site_rent_changes (org_id, unit_id, from_date, old_amount, new_amount) values ($1, $2, '2027-04-01', 30000, 36000)`, [avm, u]);
  await q(`update public.site_units set rent = 36000 where id = $1`, [u]);
  expect(await apr(u)).toBe(36000);
  // Yönetimin elle değiştirdiği kayıt korunur.
  await q(`update public.site_charges set amount = 31000 where unit_id = $1 and month = '2027-04' and kind = 'kira'`, [u]);
  await q(`update public.site_units set rent = 40000 where id = $1`, [u]);
  expect(await apr(u)).toBe(31000);
  // Kıst ay (16 Nisan'da başlayan, 15/30) yeni kirayla yine kıst; sözleşme tarihi sonradan silinse de tam aya dönmez.
  expect(await apr(u3)).toBe(15000);
  await q(`update public.site_units set rent = 36000, lease_start = null where id = $1`, [u3]);
  expect(await apr(u3)).toBe(18000);
  await as(null);
  // Vadesi geçmiş otomatik kayıt (borç) eski kirada kalır.
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on) values ($1, $2, '2026-01', 'kira', '', 36000, '2026-01-05')`, [avm, u3]);
  await q(`insert into public.site_auto_written (org_id, unit_id, month, kind, currency, base, mult, amount, due) values ($1, $2, '2026-01', 'kira', 'TRY', 36000, 1, 36000, '2026-01-05')`, [avm, u3]);
  await as(M);
  await q(`update public.site_units set rent = 50000 where id = $1`, [u3]);
  await as(null);
  expect(Number((await q(`select amount from public.site_charges where unit_id = $1 and month = '2026-01'`, [u3]))[0].amount)).toBe(36000);
});
