// Borç devri (migration borc_devri, Aşama 5a): sakin ayrılırken ödenmemiş borcu için yönetim seçim yapar (varsayılan yok):
// 'eski' → borç ayrılan sakinin döneminde kalır, aynı roldeki yeni sakin görmez, malik ve yönetim görür, ayrılan sakin arşivinde görür;
// 'yeni' → borç dairede kalır ve yeni sakin de görür (dönem sınırından önce yazılmış olsa bile). Yalnız yetkili yönetim ayrılış kaydeder. PGlite.
import { test, expect } from '@playwright/test';
import { newDb, tryCall, ID } from './db-helpers.mjs';

const M = '00000000-0000-0000-0000-0000000000d1';   // site yönetimi (master)
let db, as, q, org, unit, rT, rX;
const reset = () => db.exec('reset role');
const n = async (sql, params) => Number((await q(sql, params))[0].n);
async function addResident(role, name, uid) {
  await as(M);
  const [{ id }] = await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, $3, $4) returning id`, [org, unit, role, name]);
  const [{ code }] = await q(`select public.site_resident_code($1) code`, [id]);
  await as(uid);
  await q(`select public.accept_site_invite($1)`, [code]);
  return id;
}
const charge = async (month, amount, status = 'open') => {
  await as(M);
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, amount, status) values ($1, $2, $3, 'aidat', $4, $5)`, [org, unit, month, amount, status]);
};
const months = async (uid) => { await as(uid); return (await q(`select month from public.site_charges where unit_id = $1 order by month`, [unit])).map((r) => r.month); };

test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await db.query(`insert into auth.users (id, email, raw_user_meta_data) values ($1, 'yonetim@site.com', '{"name":"Site Yönetimi","role":"team"}')`, [M]);
  await as(ID.A);
  [{ admin_org_save: org }] = await q(`select public.admin_org_save($1)`, [{ name: 'Moda Sitesi', sector: 'site' }]);
  await q(`select public.admin_org_set_master($1, 'yonetim@site.com')`, [org]);
  await as(M);
  [{ id: unit }] = await q(`insert into public.site_units (org_id, block, no, aidat, payer) values ($1, 'A', '1', 1500, 'kiraci') returning id`, [org]);
  await addResident('malik', 'Malik', ID.L);
  rT = await addResident('kiraci', 'Eski Kiracı', ID.T);
  await charge('2026-09', 1500, 'paid');
  await charge('2026-10', 1500);
  await charge('2026-11', 1500);
});

test('ayrılış: yalnız yetkili yönetim; borç varsa seçim zorunlu; önizleme ödenmemiş borcu listeler', async () => {
  for (const who of [ID.T, ID.L, ID.X]) {
    await as(who);
    expect(await tryCall(db, `select public.site_leave_preview($1)`, [rT]), who).toMatch(/yetkin yok/);
    expect(await tryCall(db, `select public.site_resident_leave($1, 'eski')`, [rT]), who).toMatch(/yetkin yok/);
  }
  await as(M);
  const [{ p }] = await q(`select public.site_leave_preview($1) p`, [rT]);
  expect(p.debts.map((d) => d.month)).toEqual(['2026-10', '2026-11']);
  expect(Number(p.total)).toBe(3000);
  expect(await tryCall(db, `select public.site_resident_leave($1)`, [rT])).toMatch(/Seçim gerekli/);
  expect(await tryCall(db, `select public.site_resident_leave($1, 'baska')`, [rT])).toMatch(/Seçim gerekli/);
  await as(ID.X);
  expect(await tryCall(db, `select public.site_leave_debts($1)`, [rT])).toMatch(/permission denied/);
});

test('"eski sakinde kalsın": borç ayrılan sakinin döneminde; yeni kiracı görmez, malik ve yönetim görür, ayrılan sakin arşivinde görür', async () => {
  await as(M);
  const [{ r }] = await q(`select public.site_resident_leave($1, 'eski') r`, [rT]);
  expect(r).toEqual({ charges: 2, debt: 'eski' });
  await reset();
  expect(await n(`select count(*) n from public.site_residents where id = $1`, [rT])).toBe(0);
  const [{ pid }] = await q(`select id pid from public.site_periods where resident_id = $1 and ended_at is not null`, [rT]);
  expect(await n(`select count(*) n from public.site_charges where owed_by_period = $1`, [pid])).toBe(2);
  rX = await addResident('kiraci', 'Yeni Kiracı', ID.X);
  const mon = (await q(`select to_char(now() at time zone 'Europe/Istanbul', 'YYYY-MM') m`))[0].m;
  const xs = await months(ID.X); expect(xs).not.toContain('2026-10'); expect(xs).not.toContain('2026-11');   // yeni kiracı eski kiracının borcunu görmez
  expect(await months(ID.L)).toEqual(expect.arrayContaining(['2026-09', '2026-10', '2026-11']));   // malik görür
  expect(await months(M)).toEqual(['2026-09', '2026-10', '2026-11']);
  await as(ID.T);
  const [{ l }] = await q(`select public.my_past_site_periods() l`);
  const [{ a }] = await q(`select public.site_period_archive($1) a`, [l[0].id]);
  expect(a.charges.filter((c) => c.status === 'open').map((c) => c.month)).toEqual(['2026-10', '2026-11']);
  expect(mon).toBeTruthy();
});

test('"yeni sakine geçsin": borç dairede kalır, sonraki kiracı dönem sınırından önce yazılmış olsa da görür ve öder', async () => {
  await charge('2026-08', 1500);                                       // X'in dönemindeki borç
  await as(M);
  const [{ p }] = await q(`select public.site_leave_preview($1) p`, [rX]);
  expect(p.debts.map((d) => d.month)).toEqual(['2026-08']);            // T'de kalan borç X'e sayılmaz
  await q(`select public.site_resident_leave($1, 'yeni')`, [rX]);
  await reset();
  expect(await n(`select count(*) n from public.site_charges where unit_id = $1 and carried`, [unit])).toBe(1);
  await addResident('kiraci', 'Üçüncü Kiracı', ID.L2);
  const seen = await months(ID.L2);
  expect(seen).toContain('2026-08');                                    // devredilen borç
  expect(seen).not.toContain('2026-10');                                // eski kiracıda kalan borç
  await as(ID.L2);
  const [{ c }] = await q(`select count(*) c from public.site_charges where unit_id = $1 and month = '2026-08'`, [unit]);
  expect(Number(c)).toBe(1);
  await q(`update public.site_charges set status = 'review', paid_amount = 1500, paid_on = '2027-01-03' where unit_id = $1 and month = '2026-08'`, [unit]);
  await reset();
  expect((await q(`select status from public.site_charges where unit_id = $1 and month = '2026-08'`, [unit]))[0].status).toBe('review');
});

test('borç yoksa seçim gerekmez; aidatı malik ödüyorsa ayrılan kiracıya aidat borcu sayılmaz; eski istemcinin doğrudan silmesi çalışır', async () => {
  await as(M);
  await q(`update public.site_units set payer = 'malik' where id = $1`, [unit]);
  const rZ = await addResident('kiraci', 'Kısa Kiracı', ID.T);
  await charge('2027-01', 1500);
  await as(M);
  const [{ p }] = await q(`select public.site_leave_preview($1) p`, [rZ]);
  expect(p.debts).toEqual([]);
  const [{ r }] = await q(`select public.site_resident_leave($1) r`, [rZ]);
  expect(r).toEqual({ charges: 0, debt: null });
  const rW = await addResident('kiraci', 'Doğrudan Silinen', ID.T);
  await as(M);
  await q(`delete from public.site_residents where id = $1`, [rW]);
  await reset();
  expect(await n(`select count(*) n from public.site_periods where resident_id = $1 and ended_at is not null`, [rW])).toBe(1);
});
