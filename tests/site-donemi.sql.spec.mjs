// Site dönemi (migration site_donemi, Aşama 1b): AVM mağazası ve site dairesinde yeni kiracı / yeni malik önceki sakinin tahakkuk ve
// dekontlarını, kira artışlarını, ciro bildirimlerini ve daireye özel belgelerini göremez; yönetim hepsini görür; dairenin ilk sakini
// (önceki sakin yoksa) yönetimin önceden açtığı tahakkukları görür; eski kayıt dönemleri sınırsız kalır. Gerçek Postgres'te (PGlite).
import { test, expect } from '@playwright/test';
import { newDb, tryCall, ID } from './db-helpers.mjs';

const M = '00000000-0000-0000-0000-0000000000d1';   // yönetim (master)
let db, as, q, org, unit, r1;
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

test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await db.query(`insert into auth.users (id, email, raw_user_meta_data) values ($1, 'yonetim@merkezavm.com', '{"name":"AVM Yönetimi","role":"team"}')`, [M]);
  await as(ID.A);
  [{ admin_org_save: org }] = await q(`select public.admin_org_save($1)`, [{ name: 'Merkez AVM', sector: 'avm' }]);
  await q(`select public.admin_org_set_master($1, 'yonetim@merkezavm.com')`, [org]);
  await as(M);
  [{ id: unit }] = await q(`insert into public.site_units (org_id, block, no, rent, turnover_rate, lease_start, lease_end, due_day)
                            values ($1, 'Zemin kat', 'Z-1', 1000, 8, '2025-01-01', '2030-12-31', 5) returning id`, [org]);
  // Yönetim tahakkuku sakinden önce açmış (ilk kurulum).
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, amount) values ($1, $2, '2025-05', 'kira', 1000)`, [org, unit]);
});

test('dairenin ilk sakini: önceden açılmış tahakkuku görür; ciro bildirir ve dekont yükler', async () => {
  r1 = await addResident('kiraci', 'Eski Mağaza', ID.T);
  await as(ID.T);
  expect(await n(`select count(*) n from public.site_charges where unit_id = $1 and month = '2025-05'`, [unit])).toBe(1);
  await q(`insert into public.site_turnovers (org_id, unit_id, month, amount, status, reported_by) values ($1, $2, '2025-06', 50000, 'reported', $3)`, [org, unit, ID.T]);
  await q(`update public.site_charges set status = 'review', paid_amount = 1000, paid_on = '2025-05-04', receipt_path = $2 where unit_id = $1`, [unit, 'site-' + org + '/eski-dekont.jpg']);
  await as(M);
  await q(`insert into public.site_rent_changes (org_id, unit_id, from_date, old_amount, new_amount, currency, reason) values ($1, $2, '2025-06-01', 1000, 1200, 'TRY', 'TÜFE')`, [org, unit]);
  await q(`insert into public.site_documents (org_id, unit_id, audience, title, name, path) values ($1, $2, 'daire', 'Eski sözleşme', 's.pdf', $3)`, [org, unit, 'site-' + org + '/eski-sozlesme.pdf']);
  await reset();
  expect(await n(`select count(*) n from public.site_periods where unit_id = $1 and role = 'kiraci' and ended_at is null`, [unit])).toBe(1);
});

test('mağaza değişir: yeni kiracı öncekinin tahakkuk, dekont, ciro, kira artışı ve daire belgesini görmez; yönetim hepsini görür', async () => {
  await as(M);
  await q(`delete from public.site_residents where id = $1`, [r1]);
  await reset();
  expect(await n(`select count(*) n from public.site_periods where resident_id = $1 and ended_at is not null`, [r1])).toBe(1);
  await addResident('kiraci', 'Yeni Mağaza', ID.X);
  await as(M);
  const mon = (await q(`select to_char(now() at time zone 'Europe/Istanbul', 'YYYY-MM') m`))[0].m;
  await q(`insert into public.site_charges (org_id, unit_id, month, kind, amount) values ($1, $2, $3, 'kira', 1200)`, [org, unit, mon]);
  await as(ID.X);
  expect((await q(`select month from public.site_charges where unit_id = $1`, [unit])).map((r) => r.month)).toEqual([mon]);
  expect(await n(`select count(*) n from public.site_turnovers where unit_id = $1`, [unit])).toBe(0);
  expect(await n(`select count(*) n from public.site_rent_changes where unit_id = $1`, [unit])).toBe(0);
  expect(await n(`select count(*) n from public.site_documents where unit_id = $1`, [unit])).toBe(0);
  expect((await q(`select public.site_file_read_ok($1) ok`, ['site-' + org + '/eski-dekont.jpg']))[0].ok).toBe(false);
  expect((await q(`select public.site_file_read_ok($1) ok`, ['site-' + org + '/eski-sozlesme.pdf']))[0].ok).toBe(false);
  // Eski tahakkuku değiştiremez (güncelleme görünmez satıra dokunmaz).
  await q(`update public.site_charges set note = 'değişti' where unit_id = $1 and month = '2025-05'`, [unit]);
  // Yeni mağaza kendi cirosunu bildirir ve görür.
  await q(`insert into public.site_turnovers (org_id, unit_id, month, amount, status, reported_by) values ($1, $2, $3, 70000, 'reported', $4)`, [org, unit, mon, ID.X]);
  expect(await n(`select count(*) n from public.site_turnovers where unit_id = $1`, [unit])).toBe(1);
  await as(M);
  expect(await n(`select count(*) n from public.site_charges where unit_id = $1`, [unit])).toBe(2);
  expect(await n(`select count(*) n from public.site_turnovers where unit_id = $1`, [unit])).toBe(2);
  expect(await n(`select count(*) n from public.site_documents where unit_id = $1`, [unit])).toBe(1);
  expect((await q(`select note from public.site_charges where unit_id = $1 and month = '2025-05'`, [unit]))[0].note).toBeNull();
  // Eski kiracı artık bağlı değil: hiçbirini görmez.
  await as(ID.T);
  expect(await n(`select count(*) n from public.site_charges where unit_id = $1`, [unit])).toBe(0);
});

test('malik değişir: yeni malik eski malikin dekontunu görmez; kiracının dönemi etkilenmez', async () => {
  const m1 = await addResident('malik', 'Eski Malik', ID.L);
  await as(ID.L);
  const mon = (await q(`select to_char(now() at time zone 'Europe/Istanbul', 'YYYY-MM') m`))[0].m;
  expect(await n(`select count(*) n from public.site_charges where unit_id = $1`, [unit])).toBe(2);   // dairenin ilk maliki: sınır yok
  await as(M);
  await q(`delete from public.site_residents where id = $1`, [m1]);
  await addResident('malik', 'Yeni Malik', ID.L2);
  await as(ID.L2);
  // Bu ayın tahakkuku ödenmemiş: yeni malik görür; eski aylar görünmez.
  expect((await q(`select month from public.site_charges where unit_id = $1`, [unit])).map((r) => r.month)).toEqual([mon]);
  // Kiracı (X) kendi dönemini görmeye devam eder.
  await as(ID.X);
  expect(await n(`select count(*) n from public.site_charges where unit_id = $1`, [unit])).toBe(1);
});

test('eski kayıt dönemi: migration öncesi sakinin dönemi sınırsız kalır', async () => {
  await reset();
  await q(`update public.site_periods set started_at = null where unit_id = $1 and user_id = $2 and ended_at is null`, [unit, ID.X]);
  await as(ID.X);
  expect(await n(`select count(*) n from public.site_charges where unit_id = $1`, [unit])).toBe(2);
  expect(await tryCall(db, `select public.site_since($1)`, [unit])).toBeNull();
});
