// Ticari çıkış ve yeni kiracı, sözleşmesi bitmiş birim uyarısı, dövizli kirada vade günü kuru (migration ticari_cikis_kur):
// ay ortası çıkışta o ayın kirası ve ortak gideri teslim gününe kadar gün oranında kalır ve ayrılan kiracının kaydı olur; aynı ay gelen
// yeni kiracıya başlangıçtan ay sonuna kıst kayıt yazılır. Sözleşmesi bitip kiracısı duran birim için yönetime 1, 15, 30 gün sonra uyarı.
// Dövizli kira 25'inde tahmini kurla yazılır, vade günü kesinleşir; önceden ödenen kayda dokunulmaz.
import { test, expect } from '@playwright/test';
import { newDb, ID, tryCall } from './db-helpers.mjs';

const M = '00000000-0000-0000-0000-0000000000d8';
let db, as, q, avm, u1, u2, u3, u4, u5, u6;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await db.query(`insert into auth.users (id, email, raw_user_meta_data) values ($1, 'yonetim@cikis.com', '{"name":"AVM","role":"team"}')`, [M]);
  await as(ID.A);
  [{ admin_org_save: avm }] = await q(`select public.admin_org_save($1)`, [{ name: 'Çıkış AVM', sector: 'avm' }]);
  await q(`select public.admin_org_set_master($1, 'yonetim@cikis.com')`, [avm]);
  await as(M);
  const unit = async (no, extra = {}) => (await q(`insert into public.site_units (org_id, no, area, rent, currency, aidat, lease_end) values ($1, $2, 100, $3, $4, $5, $6) returning id`,
    [avm, no, extra.rent ?? 31000, extra.currency ?? 'TRY', extra.aidat ?? 3100, extra.lease_end ?? null]))[0].id;
  u1 = await unit('C-1');                                                   // ay ortası çıkış ve yeni kiracı
  u2 = await unit('C-2', { lease_end: '2099-03-31' });                      // sözleşmesi bitiyor, kiracı kalıyor
  u3 = await unit('C-3', { rent: 1000, currency: 'USD', aidat: 0 });        // dövizli
  u4 = await unit('C-4', { rent: 1000, currency: 'USD', aidat: 0 });        // dövizli, önceden ödenen
  u5 = await unit('C-5', { rent: 1000, currency: 'USD', aidat: 0 });        // dövizli, vadeden önce çıkış
  u6 = await unit('C-6', { rent: 1000, currency: 'USD', aidat: 0 });        // dövizli, yönetim tutarı elle değiştirir
  for (const u of [u1, u2, u3, u4, u5, u6]) await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, 'kiraci', 'Kiracı')`, [avm, u]);
  await q(`insert into public.site_auto (org_id, enabled, run_day, due_day, rent_due_day, start_month) values ($1, true, 1, 10, 5, '2099-03')`, [avm]);
  await as(null);
  await db.exec(`insert into public.fx_rates (day, currency, sell) values ('2099-02-25', 'USD', 40)`);
  expect((await q(`select public.site_auto_run('2099-02-25') n`))[0].n).toBe(8);   // C-1 ve C-2 kira + ortak gider, C-3…C-6 kira
});

const charges = (u, month) => q(`select kind, title, amount::float a, due_on::text d, fx::float fx, fx_estimate e from public.site_charges
  where unit_id = $1 and month = $2 order by kind, title`, [u, month]);

test('ay ortası çıkış: Mart kaydı 10 Marta kadar gün oranında, ayrılan kiracının kaydı olarak kapanır', async () => {
  await as(M);
  const [{ id: rid }] = await q(`select id from public.site_residents where unit_id = $1`, [u1]);
  await q(`select public.site_tenant_moveout($1, 'eski', '{"handover_on":"2099-03-10"}')`, [rid]);
  await as(null);
  expect((await charges(u1, '2099-03')).map((c) => [c.kind, c.title, c.a])).toEqual([['kira', '10.03.2099', 10000], ['ortak_gider', '10.03.2099', 1000]]);
  expect((await q(`select count(*)::int n from public.site_charges where unit_id = $1 and owed_by_period is not null`, [u1]))[0].n).toBe(2);   // eski kiracıda
});

test('yalnız sakin yetkisi olan yönetici çıkışı kaydeder; kayıt kapanışı tahakkuk yetkisinden bağımsız; kiracı kur işaretini değiştiremez', async () => {
  await as(M);
  const [{ org_role_save: role }] = await q(`select public.org_role_save($1, null, 'Sakin işleri', $2)`, [avm, ['residents.manage']]);
  const [{ org_invite_create: code }] = await q(`select public.org_invite_create($1, $2, '')`, [avm, role]);
  const [{ id: u7 }] = await q(`insert into public.site_units (org_id, no, area, rent, currency, aidat) values ($1, 'C-7', 100, 31000, 'TRY', 3100) returning id`, [avm]);
  const [{ id: rid }] = await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, 'kiraci', 'Kiracı') returning id`, [avm, u7]);
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on) values ($1, $2, '2099-03', 'kira', '', 31000, '2099-03-05')`, [avm, u7]);
  await as(ID.L2);
  await q(`select public.accept_org_invite($1)`, [code]);
  expect((await q(`select public.org_can($1, 'charges.manage') c`, [avm]))[0].c).toBe(false);
  await q(`select public.site_tenant_moveout($1, 'eski', '{"handover_on":"2099-03-10"}')`, [rid]);
  await as(null);
  expect((await charges(u7, '2099-03')).map((c) => c.title)).toEqual(['10.03.2099']);   // elle yazılmış kayıt: tutar aynı, kapatıldı
  // Kiracı (ID.T) kendi kaydında tahmini kur işaretini açamaz.
  const rT = (await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, 'kiraci', 'K') returning id`, [avm, u3]))[0].id;
  await as(M);
  const [{ code: c2 }] = await q(`select public.site_resident_code($1) code`, [rT]);
  await as(ID.T);
  await q(`select public.accept_site_invite($1)`, [c2]);
  await tryCall(db, `update public.site_charges set fx_estimate = false where unit_id = $1 and month = '2099-03'`, [u3]);
  await as(null);
  expect((await charges(u3, '2099-03'))[0].e).toBe(true);
});

test('dövizli birimde vadeden önce çıkış: kıst tutar tahmini kurla kalır, vade günü kesinleşir (sonraki testte)', async () => {
  await as(M);
  const [{ id: rid }] = await q(`select id from public.site_residents where unit_id = $1`, [u5]);
  await q(`select public.site_tenant_moveout($1, 'eski', '{"handover_on":"2099-03-03"}')`, [rid]);
  await as(null);
  expect(await charges(u5, '2099-03')).toEqual([{ kind: 'kira', title: '03.03.2099', a: 3870.97, d: '2099-03-05', fx: 40, e: true }]);   // 1.000 × 3/31 × 40
});

test('teslim günü kaydı henüz yazılmamış bir aya düşerse çıkış reddedilir', async () => {
  await as(M);
  const [{ id: rid }] = await q(`select id from public.site_residents where unit_id = $1`, [u6]);
  expect(await tryCall(db, `select public.site_tenant_moveout($1, 'eski', '{"handover_on":"2099-06-10"}')`, [rid])).toMatch(/henüz yazılmamış/);
  // Yönetim tutarı elle değiştirirse tahmini kur işareti kalkar, kur kendiliğinden değişmez.
  await q(`update public.site_charges set amount = 39000 where unit_id = $1 and month = '2099-03'`, [u6]);
  await as(null);
  expect((await charges(u6, '2099-03'))[0]).toMatchObject({ a: 39000, e: false });
});

test('dövizli kira: 25inde tahmini kurla, vade günü önceki günün kuruyla kesinleşir; ödenmiş kayda dokunulmaz', async () => {
  expect(await charges(u3, '2099-03')).toEqual([{ kind: 'kira', title: '', a: 40000, d: '2099-03-05', fx: 40, e: true }]);
  await as(M);
  await q(`update public.site_charges set receipt_path = 'site/d.pdf', status = 'review', paid_amount = 40000 where unit_id = $1 and month = '2099-03'`, [u4]);
  await as(null);
  await db.exec(`insert into public.fx_rates (day, currency, sell) values ('2099-03-04', 'USD', 42), ('2099-03-05', 'USD', 43)`);
  await q(`select public.site_auto_run('2099-03-04')`);   // vade gelmedi
  expect((await charges(u3, '2099-03'))[0].a).toBe(40000);
  await q(`select public.site_auto_run('2099-03-05')`);
  expect(await charges(u3, '2099-03')).toEqual([{ kind: 'kira', title: '', a: 42000, d: '2099-03-05', fx: 42, e: false }]);   // 4 Mart kuru
  expect((await charges(u4, '2099-03'))[0].a).toBe(40000);
  expect(await charges(u5, '2099-03')).toMatchObject([{ title: '03.03.2099', a: 4064.34, fx: 42, e: false }]);   // 96,77 × 42
  expect((await charges(u6, '2099-03'))[0].a).toBe(39000);
  // Vadesi olmayan dövizli kayıt ay sonunda kesinleşir.
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, title, amount, currency, fx, orig_amount, fx_estimate) values ($1, $2, '2099-02', 'kira', 'x', 40000, 'USD', 40, 1000, true)`, [avm, u6]);
  await q(`select public.site_auto_fx_fix('2099-03-08')`);   // 27 Şubat kuru gelmedi: bir hafta sonra son kurla kesinleşir
  expect((await charges(u6, '2099-02'))[0]).toMatchObject({ a: 40000, fx: 40, e: false });
  await db.exec(`insert into public.fx_rates (day, currency, sell) values ('2099-03-06', 'USD', 45)`);
  await q(`select public.site_auto_run('2099-03-07')`);   // bir kez kesinleşir
  expect((await charges(u3, '2099-03'))[0].a).toBe(42000);
});

test('aynı ay gelen kiracıya başlangıçtan ay sonuna kıst kayıt yazılır (ayın 2sinden sonra da)', async () => {
  await as(M);
  await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, 'kiraci', 'Yeni Kiracı')`, [avm, u1]);
  await q(`update public.site_units set lease_start = '2099-03-16' where id = $1`, [u1]);
  await as(null);
  await q(`select public.site_auto_run('2099-03-16')`);
  expect((await charges(u1, '2099-03')).map((c) => [c.kind, c.title, c.a, c.d])).toEqual([
    ['kira', '', 16000, '2099-03-16'], ['kira', '10.03.2099', 10000, '2099-03-05'],     // 31.000 × 16/31; vade başlangıçtan önce değil
    ['ortak_gider', '', 1600, '2099-03-16'], ['ortak_gider', '10.03.2099', 1000, '2099-03-10']
  ]);
  await q(`select public.site_auto_run('2099-03-17')`);   // ikinci gün bir şey eklemez
  expect((await charges(u1, '2099-03')).length).toBe(4);
});

test('sözleşmesi bitmiş, kiracısı duran birim: Nisan yazılmaz; yönetime 1, 15 ve 30 gün sonra uyarı', async () => {
  await q(`select public.site_auto_run('2099-03-25')`);
  expect(await charges(u2, '2099-04')).toEqual([]);
  const warn = async (day) => {
    await q(`delete from public.notifications`);
    await q(`select public.site_reminders($1::date)`, [day]);
    return (await q(`select title from public.notifications where user_id = $1 and tag like 'lease-over-%'`, [M])).map((n) => n.title);
  };
  expect(await warn('2099-04-01')).toEqual(['C-2: sözleşme bitti, kiracı birimde']);
  expect(await warn('2099-04-02')).toEqual([]);
  expect(await warn('2099-04-15')).toEqual(['C-2: sözleşme bitti, kiracı birimde']);
  expect(await warn('2099-04-30')).toEqual(['C-2: sözleşme bitti, kiracı birimde']);
});

test('yeni işlevler istemciye kapalı', async () => {
  await as(M);
  for (const f of [`public.site_auto_fx_fix('2099-03-05')`, `public.site_lease_overstay_reminders('2099-04-01')`]) {
    expect(await tryCall(db, `select ${f}`)).toMatch(/permission denied/);
  }
  await as(null);
});
