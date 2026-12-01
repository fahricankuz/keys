// Ticari çıkış ve birim sözleşme geçmişi (migration ticari_cikis, Aşama 5c + 5d): birimin son kiracısı ayrılırken sözleşme ve depozito
// geçmişe yazılır (teslim ve depozito sonucuyla), birimde sözleşme tarihleri ve depozito boşalır, kira yeni kiracıya öneri olarak kalır.
// Kurum geçmişi görür; ayrılan kiracı yalnız kendi kaydını arşivinde görür; yeni kiracı görmez. Yalnız yetkili yönetim. PGlite.
import { test, expect } from '@playwright/test';
import { newDb, tryCall, ID } from './db-helpers.mjs';

const M = '00000000-0000-0000-0000-0000000000d2';   // AVM yönetimi (master)
let db, as, q, org, unit, rT;
const reset = () => db.exec('reset role');
async function addResident(role, name, uid) {
  await as(M);
  const [{ id }] = await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, $3, $4) returning id`, [org, unit, role, name]);
  if (uid) {
    const [{ code }] = await q(`select public.site_resident_code($1) code`, [id]);
    await as(uid);
    await q(`select public.accept_site_invite($1)`, [code]);
  }
  return id;
}

test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await db.query(`insert into auth.users (id, email, raw_user_meta_data) values ($1, 'yonetim@avm.com', '{"name":"AVM Yönetimi","role":"team"}')`, [M]);
  await as(ID.A);
  [{ admin_org_save: org }] = await q(`select public.admin_org_save($1)`, [{ name: 'Moda AVM', sector: 'avm' }]);
  await q(`select public.admin_org_set_master($1, 'yonetim@avm.com')`, [org]);
  await as(M);
  [{ id: unit }] = await q(`insert into public.site_units (org_id, block, no, area, rent, currency, turnover_rate, lease_start, lease_end, vat,
      deposit_amount, deposit_kind, deposit_on) values ($1, '', 'Z-12', 80, 30000, 'TRY', 5, '2025-01-01', '2027-12-31', true, 60000, 'nakit', '2025-01-01') returning id`, [org]);
  await q(`insert into public.site_rent_changes (org_id, unit_id, from_date, old_amount, new_amount) values ($1, $2, '2026-01-01', 20000, 30000)`, [org, unit]);
  rT = await addResident('kiraci', 'Kafe Ltd.', ID.T);
});

test('yalnız yetkili yönetim; önizleme sözleşme özetini ve girişteki kirayı verir; yalnız kiracı kaydı', async () => {
  for (const who of [ID.T, ID.X]) {
    await as(who);
    expect(await tryCall(db, `select public.site_tenant_moveout($1, null, '{}')`, [rT]), who).toMatch(/yetkin yok/);
  }
  await as(M);
  const [{ p }] = await q(`select public.site_leave_preview($1) p`, [rT]);
  expect(p.lease).toMatchObject({ rent: 30000, deposit_amount: 60000, deposit_kind: 'nakit', rent_start: 20000, lease_start: '2025-01-01' });
  const rM = await addResident('malik', 'Malik', null);
  await as(M);
  expect(await tryCall(db, `select public.site_tenant_moveout($1, null, '{}')`, [rM])).toMatch(/yalnız kiracı/);
  expect((await q(`select public.site_leave_preview($1) p`, [rM]))[0].p.lease).toBeNull();
  expect(await tryCall(db, `select public.site_tenant_moveout($1, null, '{"deposit_method":"baska"}')`, [rT])).toMatch(/yöntemi geçersiz/);
  expect(await tryCall(db, `select public.site_tenant_moveout($1, null, '{"deposit_refund":-5}')`, [rT])).toMatch(/eksi olamaz/);
  expect(await tryCall(db, `select public.site_tenant_moveout($1, null, '{"handover_on":"31-12"}')`, [rT])).toMatch(/geçersiz/);
  await as(ID.X);
  expect(await tryCall(db, `select public.site_lease_snapshot($1)`, [rT])).toMatch(/permission denied/);
  expect(await tryCall(db, `select public.site_unit_rent_at($1, current_date)`, [unit])).toMatch(/permission denied/);
});

test('çıkış: sözleşme ve depozito geçmişe yazılır, birimde tarihler ve depozito boşalır, kira kalır; eski kiracı arşivinde görür', async () => {
  await as(M);
  const info = { handover_on: '2026-11-30', handover_note: 'Anahtarlar teslim alındı', deposit_method: 'oran', deposit_interest: 0,
    deposit_deducted: 5000, deposit_refund: 85000, deposit_returned_on: '2026-12-01', deposit_cut_reason: 'boya' };
  const [{ r }] = await q(`select public.site_tenant_moveout($1, null, $2) r`, [rT, info]);
  expect(r.lease).toBeTruthy();
  await reset();
  const [l] = await q(`select * from public.site_unit_leases where unit_id = $1`, [unit]);
  expect(l).toMatchObject({ tenant: 'Kafe Ltd.', currency: 'TRY', vat: true, deposit_kind: 'nakit', deposit_method: 'oran', deposit_cut_reason: 'boya',
    handover_note: 'Anahtarlar teslim alındı' });
  expect([Number(l.rent), Number(l.rent_start), Number(l.deposit_amount), Number(l.deposit_deducted), Number(l.deposit_refund)]).toEqual([30000, 20000, 60000, 5000, 85000]);
  expect(l.period_id).toBeTruthy();
  const [u] = await q(`select rent, turnover_rate, lease_start, lease_end, deposit_amount, deposit_on, deposit_returned from public.site_units where id = $1`, [unit]);
  expect(Number(u.rent)).toBe(30000);
  expect(Number(u.turnover_rate)).toBe(5);
  expect([u.lease_start, u.lease_end, u.deposit_amount, u.deposit_on, u.deposit_returned]).toEqual([null, null, null, null, null]);
  expect(Number((await q(`select count(*) n from public.site_residents where id = $1`, [rT]))[0].n)).toBe(0);

  // Ayrılan kiracı: tabloyu doğrudan göremez, kendi arşivinde görür.
  await as(ID.T);
  expect((await q(`select id from public.site_unit_leases`)).length).toBe(0);
  const [{ ps }] = await q(`select public.my_past_site_periods() ps`);
  const [{ a }] = await q(`select public.site_period_archive($1) a`, [ps[0].id]);
  expect(a.lease).toMatchObject({ tenant: 'Kafe Ltd.', deposit_method: 'oran', handover_on: '2026-11-30' });
  expect(a.lease.created_by).toBeUndefined();
  // Kurum üyesi görür; istemci tabloya yazamaz.
  await as(M);
  expect((await q(`select id from public.site_unit_leases where unit_id = $1`, [unit])).length).toBe(1);
  expect(await tryCall(db, `insert into public.site_unit_leases (org_id, unit_id) values ($1, $2)`, [org, unit])).toMatch(/row-level security|permission denied/);
  expect(await tryCall(db, `update public.site_unit_leases set tenant = 'x'`)).toMatch(/permission denied/);
  expect(await tryCall(db, `delete from public.site_unit_leases`)).toMatch(/permission denied/);
});

test('yeni kiracı eski sözleşmeyi görmez; teminat mektubunda yöntem ve tutar yazılmaz; başka kiracı kaydı varken sözleşme sürüyorsa birime dokunulmaz; borç kararı zorunlu', async () => {
  await as(M);
  await q(`update public.site_units set lease_start = '2026-12-01', deposit_amount = 100000, deposit_kind = 'teminat', deposit_bank = 'Banka', deposit_until = '2027-12-01' where id = $1`, [unit]);
  const rX = await addResident('kiraci', 'Yeni Mağaza', ID.X);
  await as(ID.X);
  expect((await q(`select id from public.site_unit_leases`)).length).toBe(0);

  // Aynı birimde ikinci kiracı kaydı varken önizleme bunu söyler; "sözleşme sürüyor" (site_resident_leave) birime dokunmaz.
  const rY = await addResident('kiraci', 'Yeni Mağaza ortak', null);
  await as(M);
  expect((await q(`select public.site_leave_preview($1) p`, [rY]))[0].p.lease).toMatchObject({ others: 1, deposit_kind: 'teminat' });
  await q(`select public.site_resident_leave($1)`, [rY]);
  expect(Number((await q(`select count(*) n from public.site_unit_leases where unit_id = $1`, [unit]))[0].n)).toBe(1);
  expect((await q(`select deposit_amount from public.site_units where id = $1`, [unit]))[0].deposit_amount).not.toBeNull();

  await q(`insert into public.site_charges (org_id, unit_id, month, kind, amount, status) values ($1, $2, '2027-01', 'kira', 30000, 'open')`, [org, unit]);
  expect(await tryCall(db, `select public.site_tenant_moveout($1, null, '{"deposit_method":"oran","deposit_refund":1}')`, [rX])).toMatch(/Seçim gerekli/);
  expect(Number((await q(`select count(*) n from public.site_unit_leases where unit_id = $1`, [unit]))[0].n)).toBe(1);   // başarısız deneme yazmaz
  await q(`update public.site_units set deposit_returned_on = '2027-01-15' where id = $1`, [unit]);
  expect((await q(`select public.site_leave_preview($1) p`, [rX]))[0].p.lease.others).toBe(0);
  const [{ r }] = await q(`select public.site_tenant_moveout($1, 'eski', '{"deposit_method":"oran","deposit_refund":1,"deposit_returned_on":"2027-02-01"}') r`, [rX]);
  expect(r).toMatchObject({ charges: 1, debt: 'eski' });
  await reset();
  const [l] = await q(`select *, deposit_returned_on::text ret from public.site_unit_leases where unit_id = $1 order by ended_at desc, created_at desc limit 1`, [unit]);
  expect(l).toMatchObject({ tenant: 'Yeni Mağaza', deposit_kind: 'teminat', deposit_bank: 'Banka', deposit_method: null, deposit_refund: null });
  expect(l.ret).toBe("2027-02-01");
});

test('mektup iade edilmeden kapanan sözleşme: boş gönderilen iade günü birimdekinin yerine geçer; bitiş hatırlatması geçmişten sürer', async () => {
  await as(M);
  await q(`update public.site_units set lease_start = '2027-03-01', deposit_amount = 50000, deposit_kind = 'teminat', deposit_bank = 'Banka',
    deposit_until = '2027-06-30', deposit_returned_on = '2027-03-02' where id = $1`, [unit]);
  const rZ = await addResident('kiraci', 'Üçüncü Mağaza', null);
  await as(M);
  await q(`select public.site_tenant_moveout($1, 'eski', '{"deposit_returned_on":null,"deposit_cut_reason":""}')`, [rZ]);
  await reset();
  const [l] = await q(`select id, deposit_returned_on from public.site_unit_leases where tenant = 'Üçüncü Mağaza'`);
  expect(l.deposit_returned_on).toBeNull();
  const nots = async () => Number((await q(`select count(*) n from public.notifications where tag like 'deposit-' || $1 || '-%'`, [l.id]))[0].n);
  expect(await nots()).toBe(0);
  await q(`select public.site_deposit_reminders('2027-05-31')`);
  expect(await nots()).toBeGreaterThan(0);
  const [{ title, body }] = await q(`select title, body from public.notifications where tag like 'deposit-' || $1 || '-%' limit 1`, [l.id]);
  expect(title).toMatch(/30 gün sonra bitiyor/);
  expect(body).toMatch(/Üçüncü Mağaza ayrıldı/);
});
