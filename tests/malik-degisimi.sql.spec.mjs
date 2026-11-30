// Malik değişimi (migration malik_degisimi, Aşama 5b): yalnız yetkili yönetim; yeni malikin adı ve (borç varsa) borç seçimi zorunlu;
// eski malikin dönemi kapanır, siteye bağlı mülkünün bağlantısı çözülür, yeni malik kaydı açılır; kiracı yerinde kalır;
// "eski malikte kalsın" seçilen borcu yeni malik görmez, sonraki tahakkukları görür. PGlite.
import { test, expect } from '@playwright/test';
import { newDb, tryCall, ID } from './db-helpers.mjs';

const M = '00000000-0000-0000-0000-0000000000d1';
let db, as, q, org, unit, rL, rX;
const reset = () => db.exec('reset role');
const n = async (sql, params) => Number((await q(sql, params))[0].n);
async function addResident(role, name, uid) {
  await as(M);
  const [{ id }] = await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, $3, $4) returning id`, [org, unit, role, name]);
  if (!uid) return id;
  const [{ code }] = await q(`select public.site_resident_code($1) code`, [id]);
  await as(uid);
  await q(`select public.accept_site_invite($1)`, [code]);
  return id;
}

test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await db.query(`insert into auth.users (id, email, raw_user_meta_data) values ($1, 'yonetim@site.com', '{"name":"Site Yönetimi","role":"team"}')`, [M]);
  await as(ID.A);
  [{ admin_org_save: org }] = await q(`select public.admin_org_save($1)`, [{ name: 'Moda Sitesi', sector: 'site' }]);
  await q(`select public.admin_org_set_master($1, 'yonetim@site.com')`, [org]);
  await as(M);
  [{ id: unit }] = await q(`insert into public.site_units (org_id, block, no, aidat, payer) values ($1, 'A', '1', 1500, 'malik') returning id`, [org]);
  rL = await addResident('malik', 'Eski Malik', ID.L);
  rX = await addResident('kiraci', 'Kiracı', ID.X);
  await as(ID.L);
  await q(`select public.link_site_unit('p1', $1)`, [unit]);
  await as(M);
  for (const m of ['2026-10', '2026-11'])
    await q(`insert into public.site_charges (org_id, unit_id, month, kind, amount) values ($1, $2, $3, 'aidat', 1500)`, [org, unit, m]);
});

test('yetki ve zorunlu bilgiler: yalnız yönetim; yeni malikin adı ve borç seçimi gerekli; yalnız malik kaydı', async () => {
  for (const who of [ID.L, ID.X, ID.T]) {
    await as(who);
    expect(await tryCall(db, `select public.site_owner_change($1, 'eski', 'Yeni Malik')`, [rL]), who).toMatch(/yetkin yok/);
  }
  await as(M);
  expect(await tryCall(db, `select public.site_owner_change($1, 'eski', '  ')`, [rL])).toMatch(/adı gerekli/);
  expect(await tryCall(db, `select public.site_owner_change($1, null, 'Yeni Malik')`, [rL])).toMatch(/Seçim gerekli/);
  expect(await tryCall(db, `select public.site_owner_change($1, 'eski', 'Yeni Malik')`, [rX])).toMatch(/Yalnız malik/);
  await reset();
  expect(await n(`select count(*) n from public.site_residents where id = $1`, [rL])).toBe(1);     // başarısız denemeler bir şey değiştirmedi
});

test('malik değişir: eski malikin dönemi kapanır, mülk bağlantısı çözülür, yeni malik açılır, kiracı kalır; eski borç yeni malike gizli', async () => {
  await as(M);
  const [{ r }] = await q(`select public.site_owner_change($1, 'eski', 'Yeni Malik', '05001112233', 'Ev2@Ornek.com') r`, [rL]);
  expect(r).toMatchObject({ charges: 2, unlinked: 1 });
  await reset();
  expect(await n(`select count(*) n from public.site_residents where id = $1`, [rL])).toBe(0);
  expect(await n(`select count(*) n from public.site_periods where resident_id = $1 and ended_at is not null`, [rL])).toBe(1);
  expect((await q(`select site_unit_id from public.properties where id = 'p1'`))[0].site_unit_id).toBeNull();
  const [nw] = await q(`select role, name, email from public.site_residents where id = $1`, [r.new_id]);
  expect(nw).toEqual({ role: 'malik', name: 'Yeni Malik', email: 'ev2@ornek.com' });
  expect(await n(`select count(*) n from public.site_periods where resident_id = $1 and ended_at is null`, [rX])).toBe(1);   // kiracı etkilenmez
  // Yeni malik bağlanır: eski malikte kalan borcu görmez; sonraki tahakkuku görür.
  const [{ code }] = await (async () => { await as(M); return q(`select public.site_resident_code($1) code`, [r.new_id]); })();
  await as(ID.L2);
  await q(`select public.accept_site_invite($1)`, [code]);
  await as(M);
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, amount) values ($1, $2, '2027-01', 'aidat', 1500)`, [org, unit]);
  await as(ID.L2);
  expect((await q(`select month from public.site_charges where unit_id = $1 order by month`, [unit])).map((x) => x.month)).toEqual(['2027-01']);
  await as(ID.L);
  const [{ l }] = await q(`select public.my_past_site_periods() l`);
  expect(l.map((x) => x.role)).toEqual(['malik']);                     // eski malik arşivinde
});
