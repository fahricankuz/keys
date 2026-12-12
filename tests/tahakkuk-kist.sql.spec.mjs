// Tahakkuk zamanı, kıst kira ve hatırlatma (migration tahakkuk_kist_hatirlatma): ayın kaydı önceki ayın 25'inde yazılır (25'i kaçarsa ay
// içinde); AVM'de ay ortası başlayan ya da biten sözleşmede kira ve ortak gider gün oranında, vade başlangıçtan önceye düşmez; yönetim tutarı
// elle değiştirir, kiracı değiştiremez; mülk sahibi tarafında gecikme 5 ve 15 gün sonra; ticari çıkışta ortak gider günü geçmişe yazılır.
import { test, expect } from '@playwright/test';
import { newDb, ID, tryCall } from './db-helpers.mjs';

const M = '00000000-0000-0000-0000-0000000000d5';
let db, as, q, avm, site, a1, a2, a3, a4, s1;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await db.query(`insert into auth.users (id, email, raw_user_meta_data) values ($1, 'yonetim@kist.com', '{"name":"AVM","role":"team"}')`, [M]);
  await as(ID.A);
  [{ admin_org_save: avm }] = await q(`select public.admin_org_save($1)`, [{ name: 'Kıst AVM', sector: 'avm' }]);
  [{ admin_org_save: site }] = await q(`select public.admin_org_save($1)`, [{ name: 'Kıst Sitesi', sector: 'site' }]);
  await q(`select public.admin_org_set_master($1, 'yonetim@kist.com')`, [avm]);
  await q(`select public.admin_org_set_master($1, 'yonetim@kist.com')`, [site]);
  await as(M);
  // a1: tam ay. a2: 20 Mart'ta başlıyor. a3: 10 Mart'ta bitiyor. a4: kiracısız (yazılmaz).
  [{ id: a1 }] = await q(`insert into public.site_units (org_id, no, area, rent, currency, aidat) values ($1, 'K-1', 100, 31000, 'TRY', 3100) returning id`, [avm]);
  [{ id: a2 }] = await q(`insert into public.site_units (org_id, no, area, rent, currency, aidat, lease_start) values ($1, 'K-2', 100, 31000, 'TRY', 3100, '2026-03-20') returning id`, [avm]);
  [{ id: a3 }] = await q(`insert into public.site_units (org_id, no, area, rent, currency, aidat, lease_end, aidat_due_day) values ($1, 'K-3', 100, 31000, 'TRY', 3100, '2026-03-10', 20) returning id`, [avm]);
  [{ id: a4 }] = await q(`insert into public.site_units (org_id, no, area, rent, currency) values ($1, 'K-4', 100, 31000, 'TRY') returning id`, [avm]);
  for (const u of [a1, a2, a3]) await q(`insert into public.site_residents (org_id, unit_id, role, name, user_id) values ($1, $2, 'kiraci', 'Kiracı', $3)`, [avm, u, u === a1 ? ID.T : null]);
  await q(`insert into public.site_auto (org_id, enabled, run_day, due_day, rent_due_day, start_month) values ($1, true, 1, 10, 5, '2026-03')`, [avm]);
  [{ id: s1 }] = await q(`insert into public.site_units (org_id, block, no, area, aidat) values ($1, 'A', '1', 100, 1500) returning id`, [site]);
  await q(`update public.site_auto set enabled = true, run_day = 1, due_day = 2, start_month = '2026-03', last_month = null where org_id = $1`, [site]);
  await as(null);
});

const charges = (oid, month) => q(`select u.no, c.kind, c.amount::text, c.due_on::text from public.site_charges c join public.site_units u on u.id = c.unit_id
  where c.org_id = $1 and c.month = $2 order by u.no, c.kind`, [oid, month]);

test('Mart kaydı 25 Şubatta yazılır; 24 Şubatta yazılmaz; ay içinde ikinci çalıştırma eklemez', async () => {
  expect((await q(`select public.site_auto_run('2026-02-24') n`))[0].n).toBe(0);
  expect((await q(`select public.site_auto_run('2026-02-25') n`))[0].n).toBeGreaterThan(0);
  expect(await charges(site, '2026-03')).toEqual([{ no: '1', kind: 'aidat', amount: '1500', due_on: '2026-03-02' }]);
  expect((await q(`select public.site_auto_run('2026-03-01') n`))[0].n).toBe(0);
  expect((await q(`select last_month from public.site_auto where org_id = $1`, [site]))[0].last_month).toBe('2026-03');
});

test('AVM: tam ay, 20 Martta başlayan 12/31, 10 Martta biten 10/31; vade başlangıçtan önce değil; kiracısız birim yok', async () => {
  expect(await charges(avm, '2026-03')).toEqual([
    { no: 'K-1', kind: 'kira', amount: '31000.00', due_on: '2026-03-05' },
    { no: 'K-1', kind: 'ortak_gider', amount: '3100', due_on: '2026-03-10' },     // tam ay: tutar aynen
    { no: 'K-2', kind: 'kira', amount: '12000.00', due_on: '2026-03-20' },          // 31.000 × 12/31; vade 5 Mart değil, başlangıç
    { no: 'K-2', kind: 'ortak_gider', amount: '1200.00', due_on: '2026-03-20' },
    { no: 'K-3', kind: 'kira', amount: '10000.00', due_on: '2026-03-05' },          // 31.000 × 10/31
    { no: 'K-3', kind: 'ortak_gider', amount: '1000.00', due_on: '2026-03-20' }     // birimin kendi ortak gider günü
  ]);
  // Nisan: K-3'ün sözleşmesi bitti, yazılmaz; K-2 tam ay.
  await q(`select public.site_auto_run('2026-03-25')`);
  expect((await charges(avm, '2026-04')).map((c) => [c.no, c.kind, c.amount])).toEqual([
    ['K-1', 'kira', '31000.00'], ['K-1', 'ortak_gider', '3100'], ['K-2', 'kira', '31000.00'], ['K-2', 'ortak_gider', '3100']
  ]);
});

test('25i kaçarsa ay içinde yazılır', async () => {
  await as(M);
  await q(`update public.site_auto set last_month = '2026-04' where org_id = $1`, [site]);
  await as(null);
  await q(`select public.site_auto_run('2026-05-03')`);                      // AVM'nin Mayıs'ı da yazılır
  expect(await charges(site, '2026-05')).toEqual([{ no: '1', kind: 'aidat', amount: '1500', due_on: '2026-05-02' }]);
});

test('yönetim kıst tutarı elle değiştirir; kiracı tutara dokunamaz', async () => {
  const [{ id }] = await q(`select id from public.site_charges where unit_id = $1 and month = '2026-03' and kind = 'kira'`, [a2]);
  await as(M);
  await q(`update public.site_charges set amount = 12500, due_on = '2026-03-25' where id = $1`, [id]);
  expect((await q(`select amount::text, due_on::text from public.site_charges where id = $1`, [id]))[0]).toEqual({ amount: '12500', due_on: '2026-03-25' });
  const [{ id: own }] = await q(`select id from public.site_charges where unit_id = $1 and month = '2026-03' and kind = 'kira'`, [a1]);
  await as(ID.T);
  expect(await tryCall(db, `update public.site_charges set amount = 1 where id = $1`, [own])).toMatch(/yalnızca yönetim/);
  await as(null);
});

test('mülk sahibi tarafı: gecikme yalnız 5 ve 15 gün sonra; araya ve 22 gün sonraya gitmez', async () => {
  await q(`update public.properties set due_day = 5, start_date = '2020-01-01', contract_end = '2099-01-01' where id = 'p1'`);
  const late = async (day) => {
    await q(`delete from public.notifications`);
    await q(`select public.daily_reminders($1::date)`, [day]);
    return (await q(`select title from public.notifications where user_id = $1`, [ID.T])).some((n) => n.title === 'Kira gecikti');
  };
  expect(await late('2026-06-06')).toBe(false);   // eskiden 1 gün sonra giderdi
  expect(await late('2026-06-10')).toBe(true);    // 5 gün
  expect(await late('2026-06-13')).toBe(false);   // eskiden 8 gün sonra giderdi
  expect(await late('2026-06-20')).toBe(true);    // 15 gün
  expect(await late('2026-06-27')).toBe(false);
  // Ayın son günü vadeli kira: 5 ve 15 gün sonrası ertesi aya düşer.
  await q(`update public.properties set due_day = 31 where id = 'p1'`);
  expect(await late('2026-05-05')).toBe(true);    // 30 Nisan + 5
  expect(await late('2026-05-15')).toBe(true);    // 30 Nisan + 15
  expect(await late('2026-05-08')).toBe(false);
});

test('ticari çıkış: ortak gider günü sözleşme geçmişine yazılır; eski kiracı teslim notunu arşivinde görür', async () => {
  await as(M);
  await q(`update public.site_units set lease_start = '2025-01-01', lease_end = null, due_day = 7, aidat_due_day = 12 where id = $1`, [a1]);
  const [{ id: rid }] = await q(`select id from public.site_residents where unit_id = $1 and role = 'kiraci'`, [a1]);
  // Gelecek ayın önceden yazılmış kaydı: ödenmemişse silinir; dekontu gelmiş olan ve bu ayınki kalır.
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, amount, status) values ($1, $2, '2099-01', 'kira', 31000, 'open'), ($1, $2, '2099-01', 'ortak_gider', 3100, 'open')`, [avm, a1]);
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, title, amount, status, receipt_path) values ($1, $2, '2099-02', 'kira', '', 31000, 'open', 'site/x.pdf')`, [avm, a1]);
  await q(`select public.site_tenant_moveout($1, 'eski', $2)`, [rid, { handover_on: '2026-06-30', handover_note: 'Anahtar teslim alındı' }]);
  expect((await q(`select due_day, aidat_due_day from public.site_unit_leases where unit_id = $1`, [a1]))[0]).toEqual({ due_day: 7, aidat_due_day: 12 });
  expect((await q(`select month from public.site_charges where unit_id = $1 and month >= '2099-01' order by month`, [a1])).map((r) => r.month)).toEqual(['2099-02']);
  expect(Number((await q(`select count(*) n from public.site_charges where unit_id = $1 and month = '2026-03'`, [a1]))[0].n)).toBe(2);   // geçmiş aylar kalır
  await as(ID.T);
  const [{ ps }] = await q(`select public.my_past_site_periods() ps`);
  const [{ a }] = await q(`select public.site_period_archive($1) a`, [ps[0].id]);
  expect(a.lease).toMatchObject({ handover_note: 'Anahtar teslim alındı', aidat_due_day: 12 });
  await as(null);
});
