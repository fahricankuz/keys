// Ödeme günü 1–31 ve ay sonu (migration odeme_gunu_ay_sonu): gün o ayda yoksa vade ayın son günü (31 = her ayın son günü);
// AVM'de kurumun kira ve ortak gider günü, birimde boşsa kullanılır; eski kayıtlarda ortak gider vadesi değişmez.
// Mülk sahibi hatırlatması, kira belgesi ve konut sitesi aidatı aynı kurala uyar.
import { test, expect } from '@playwright/test';
import { newDb, ID, tryCall } from './db-helpers.mjs';

const M = '00000000-0000-0000-0000-0000000000d4';
let db, as, q, avm, site, a1, a2, a3, s1;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await db.query(`insert into auth.users (id, email, raw_user_meta_data) values ($1, 'yonetim@ayaz.com', '{"name":"AVM","role":"team"}')`, [M]);
  await as(ID.A);
  [{ admin_org_save: avm }] = await q(`select public.admin_org_save($1)`, [{ name: 'Ayaz AVM', sector: 'avm' }]);
  [{ admin_org_save: site }] = await q(`select public.admin_org_save($1)`, [{ name: 'Çınar Sitesi', sector: 'site' }]);
  await q(`select public.admin_org_set_master($1, 'yonetim@ayaz.com')`, [avm]);
  await q(`select public.admin_org_set_master($1, 'yonetim@ayaz.com')`, [site]);
  await as(M);
  // a1: gün yok (kurumun günleri). a2: kendi kira günü 30, ortak gider günü 15. a3: kira günü 5, ortak gider günü yok (kurumun).
  [{ id: a1 }] = await q(`insert into public.site_units (org_id, no, area, rent, currency, aidat) values ($1, 'A-1', 100, 10000, 'TRY', 1000) returning id`, [avm]);
  [{ id: a2 }] = await q(`insert into public.site_units (org_id, no, area, rent, currency, aidat, due_day, aidat_due_day) values ($1, 'A-2', 100, 20000, 'TRY', 2000, 30, 15) returning id`, [avm]);
  [{ id: a3 }] = await q(`insert into public.site_units (org_id, no, area, rent, currency, aidat, due_day) values ($1, 'A-3', 100, 30000, 'TRY', 3000, 5) returning id`, [avm]);
  for (const u of [a1, a2, a3]) await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, 'kiraci', 'Kiracı')`, [avm, u]);
  [{ id: s1 }] = await q(`insert into public.site_units (org_id, block, no, area, aidat) values ($1, 'A', '1', 100, 1500) returning id`, [site]);
  await as(null);
});

const due = (month, day) => q(`select public.due_in($1, $2)::text d`, [month, day]).then((r) => r[0].d);
const charges = (oid, month) => q(`select u.no, c.kind, c.due_on::text from public.site_charges c join public.site_units u on u.id = c.unit_id
  where c.org_id = $1 and c.month = $2 order by u.no, c.kind`, [oid, month]);

test('due_in: gün o ayda yoksa ayın son günü; artık yıl; boş gün ayın 1i', async () => {
  expect(await due('2026-02', 30)).toBe('2026-02-28');
  expect(await due('2026-02', 31)).toBe('2026-02-28');
  expect(await due('2028-02', 29)).toBe('2028-02-29');
  expect(await due('2028-02', 31)).toBe('2028-02-29');
  expect(await due('2026-04', 31)).toBe('2026-04-30');
  expect(await due('2026-01', 31)).toBe('2026-01-31');
  expect(await due('2026-12', 31)).toBe('2026-12-31');
  expect(await due('2026-03', 5)).toBe('2026-03-05');
  expect(await due('2026-03', null)).toBe('2026-03-01');
});

test('ödeme günü 1–31 kabul edilir, dışı reddedilir (mülk, birim, kurum ayarı)', async () => {
  await as(ID.L);
  await q(`update public.properties set due_day = 31 where id = 'p1'`);
  expect(await tryCall(db, `update public.properties set due_day = 32 where id = 'p1'`)).toMatch(/due_day_check/);
  expect(await tryCall(db, `update public.properties set due_day = 0 where id = 'p1'`)).toMatch(/due_day_check/);
  await as(M);
  await q(`update public.site_units set due_day = 31 where id = $1`, [a3]);
  await q(`update public.site_units set due_day = 5 where id = $1`, [a3]);
  expect(await tryCall(db, `update public.site_units set due_day = 32 where id = $1`, [a3])).toMatch(/due_day_check/);
  expect(await tryCall(db, `update public.site_units set aidat_due_day = 32 where id = $1`, [a3])).toMatch(/aidat_due_day_check/);
  await q(`insert into public.site_auto (org_id, enabled, run_day, due_day, rent_due_day) values ($1, true, 1, 31, 31)`, [avm]);
  expect(await tryCall(db, `update public.site_auto set rent_due_day = 32 where org_id = $1`, [avm])).toMatch(/rent_due_day_check/);
  expect(await tryCall(db, `update public.site_auto set due_day = 0 where org_id = $1`, [avm])).toMatch(/due_day_check/);
  await as(null);
});

test('AVM otomatik kira: birimin günü, yoksa kurumun kira günü; ortak gider: birimin, yoksa kurumun ortak gider günü; Şubatta ay sonu', async () => {
  await as(M);
  await q(`update public.site_auto set due_day = 10, rent_due_day = 31, start_month = null, last_month = null where org_id = $1`, [avm]);
  await as(null);
  await q(`select public.site_auto_run('2026-02-01')`);
  expect(await charges(avm, '2026-02')).toEqual([
    { no: 'A-1', kind: 'kira', due_on: '2026-02-28' },          // kurumun kira günü: ayın son günü
    { no: 'A-1', kind: 'ortak_gider', due_on: '2026-02-10' },   // kurumun ortak gider günü
    { no: 'A-2', kind: 'kira', due_on: '2026-02-28' },          // kendi günü 30, Şubatta yok
    { no: 'A-2', kind: 'ortak_gider', due_on: '2026-02-15' },   // kendi ortak gider günü
    { no: 'A-3', kind: 'kira', due_on: '2026-02-05' },
    { no: 'A-3', kind: 'ortak_gider', due_on: '2026-02-10' }
  ]);
  await q(`select public.site_auto_run('2026-04-01')`);
  expect((await charges(avm, '2026-04')).filter((c) => c.no === 'A-1')).toEqual([
    { no: 'A-1', kind: 'kira', due_on: '2026-04-30' }, { no: 'A-1', kind: 'ortak_gider', due_on: '2026-04-10' }
  ]);
});

test('eski ayar (kurumun kira günü yok): ortak gider vadesi eskisi gibi kira vadesiyle aynı, gün yoksa boş', async () => {
  await as(M);
  await q(`update public.site_auto set rent_due_day = null, due_day = 10 where org_id = $1`, [avm]);
  await as(null);
  await q(`select public.site_auto_run('2026-05-01')`);
  expect(await charges(avm, '2026-05')).toEqual([
    { no: 'A-1', kind: 'kira', due_on: null },
    { no: 'A-1', kind: 'ortak_gider', due_on: null },
    { no: 'A-2', kind: 'kira', due_on: '2026-05-30' },
    { no: 'A-2', kind: 'ortak_gider', due_on: '2026-05-15' },   // birimin kendi ortak gider günü yine geçerli
    { no: 'A-3', kind: 'kira', due_on: '2026-05-05' },
    { no: 'A-3', kind: 'ortak_gider', due_on: '2026-05-05' }    // kira günüyle aynı (eski davranış)
  ]);
});

test('konut sitesi: aidat günü ayın son günü (31) Şubatta 28 olur', async () => {
  await as(M);
  await q(`update public.site_auto set enabled = true, run_day = 1, due_day = 31, start_month = null, last_month = null where org_id = $1`, [site]);
  await as(null);
  await q(`select public.site_auto_run('2026-02-01')`);
  expect(await charges(site, '2026-02')).toEqual([{ no: '1', kind: 'aidat', due_on: '2026-02-28' }]);
});

test('mülk sahibi hatırlatması: ödeme günü 31 iken Nisanda kira günü 30 Nisan', async () => {
  await as(null);
  await q(`update public.properties set due_day = 31, start_date = '2020-01-01', contract_end = '2099-01-01' where id = 'p1'`);
  await q(`delete from public.notifications`);
  await q(`select public.daily_reminders('2026-04-30')`);
  expect((await q(`select title from public.notifications where user_id = $1`, [ID.T])).map((n) => n.title)).toContain('Bugün kira günü');
  await q(`delete from public.notifications`);
  await q(`select public.daily_reminders('2026-05-05')`);   // Nisan kirası ödenmedi: 5 gün sonra gecikme
  expect((await q(`select title from public.notifications where user_id = $1`, [ID.T])).map((n) => n.title)).toContain('Kira gecikti');
  expect((await q(`select body from public.notifications where user_id = $1 and title = 'Kira gecikti'`, [ID.T]))[0].body).toMatch(/^30\.04\.2026 vadeli kira 5 gündür/);
  // Sözleşme bu ay başladıysa geçen ay için gecikme gitmez.
  await q(`delete from public.notifications`);
  await q(`update public.properties set start_date = '2026-05-01' where id = 'p1'`);
  await q(`select public.daily_reminders('2026-05-01')`);
  expect((await q(`select title from public.notifications where user_id = $1`, [ID.T])).map((n) => n.title)).not.toContain('Kira gecikti');
  await q(`update public.properties set start_date = '2020-01-01' where id = 'p1'`);
});

test('kira belgesi: ödeme günü 31 iken 30 Nisanda ödenen kira zamanında, 1 Mayısta ödenen geç', async () => {
  await as(null);
  await q(`insert into public.payments (property_id, month, kind, status, amount, paid_on) values
    ('p1', '2026-04', 'kira', 'approved', 30000, '2026-04-30'), ('p1', '2026-06', 'kira', 'approved', 30000, '2026-07-01')`);
  await as(ID.T);
  const [{ r }] = await q(`select public.create_rent_certificate('p1', '2026-04', '2026-06') r`);
  expect(r.data.rows.map((x) => [x.month, x.on_time])).toEqual([['2026-04', true], ['2026-06', false]]);
});
