// 25'inden sonraki değişiklikler (migration tahakkuk_uzlasma): Mart kaydı 25 Şubat'ta yazıldıktan sonra ay sonuna kadar ve 1 Mart'ta iş
// değişiklikleri uygular: yeni kiracı → eksik kayıt; kira / sözleşme / ödeme günü değişikliği → ödenmemiş, elle değiştirilmemiş kayıt
// güncellenir; birim artık uygun değil → silinir. Yönetimin sildiği kayıt yeniden yazılmaz; elle değiştirilen ve dekontu gelen kayda
// dokunulmaz; ayın 2–24'ünde iş o aya dokunmaz. Konutta aidat değişikliği de uygulanır. Not tablosu istemciye kapalı.
import { test, expect } from '@playwright/test';
import { newDb, ID, tryCall } from './db-helpers.mjs';

const M = '00000000-0000-0000-0000-0000000000d6';
let db, as, q, avm, site, b1, b2, b3, b4, b5, s1;
test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  await db.query(`insert into auth.users (id, email, raw_user_meta_data) values ($1, 'yonetim@uzlasma.com', '{"name":"AVM","role":"team"}')`, [M]);
  await as(ID.A);
  [{ admin_org_save: avm }] = await q(`select public.admin_org_save($1)`, [{ name: 'Uzlaşma AVM', sector: 'avm' }]);
  [{ admin_org_save: site }] = await q(`select public.admin_org_save($1)`, [{ name: 'Uzlaşma Sitesi', sector: 'site' }]);
  await q(`select public.admin_org_set_master($1, 'yonetim@uzlasma.com')`, [avm]);
  await q(`select public.admin_org_set_master($1, 'yonetim@uzlasma.com')`, [site]);
  await as(M);
  // b1: kira değişecek. b2: kiracısız (sonradan kiracı gelecek). b3: sözleşmesi sonradan Şubat'ta bitirilecek. b4: yönetim kaydını silecek.
  // b5: yönetim tutarı elle değiştirecek.
  const unit = async (no) => (await q(`insert into public.site_units (org_id, no, area, rent, currency, aidat) values ($1, $2, 100, 31000, 'TRY', 3100) returning id`, [avm, no]))[0].id;
  [b1, b2, b3, b4, b5] = [await unit('U-1'), await unit('U-2'), await unit('U-3'), await unit('U-4'), await unit('U-5')];
  for (const u of [b1, b3, b4, b5]) await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, 'kiraci', 'Kiracı')`, [avm, u]);
  await q(`insert into public.site_auto (org_id, enabled, run_day, due_day, rent_due_day, start_month) values ($1, true, 1, 10, 5, '2026-03')`, [avm]);
  [{ id: s1 }] = await q(`insert into public.site_units (org_id, block, no, area, aidat) values ($1, 'A', '1', 100, 1500) returning id`, [site]);
  await q(`update public.site_auto set enabled = true, run_day = 1, due_day = 5, start_month = '2026-03', last_month = null where org_id = $1`, [site]);
  await as(null);
});

const rows = (oid) => q(`select u.no, c.kind, c.amount::float a, c.due_on::text d from public.site_charges c join public.site_units u on u.id = c.unit_id
  where c.org_id = $1 and c.month = '2026-03' order by u.no, c.kind`, [oid]);
const run = (day) => q(`select public.site_auto_run($1::date) n`, [day]).then((r) => r[0].n);

test('25 Şubat: Mart yazılır; kiracısız birim yok', async () => {
  expect(await run('2026-02-25')).toBe(9);   // 4 birim × 2 + site aidatı
  expect((await rows(avm)).map((r) => r.no + ' ' + r.kind)).toEqual(['U-1 kira', 'U-1 ortak_gider', 'U-3 kira', 'U-3 ortak_gider', 'U-4 kira', 'U-4 ortak_gider', 'U-5 kira', 'U-5 ortak_gider']);
});

test('25inden sonra: kira, ödeme günü, yeni kiracı, biten sözleşme, aidat uygulanır; silinen ve elle değişen korunur', async () => {
  await as(M);
  await q(`update public.site_units set rent = 40000, due_day = 12 where id = $1`, [b1]);                       // kira ve gün değişti
  await q(`insert into public.site_residents (org_id, unit_id, role, name) values ($1, $2, 'kiraci', 'Yeni Kiracı')`, [avm, b2]);   // yeni kiracı
  await q(`update public.site_units set lease_end = '2026-02-27' where id = $1`, [b3]);                          // Mart'tan önce bitti
  await q(`delete from public.site_charges where unit_id = $1 and month = '2026-03' and kind = 'kira'`, [b4]);   // yönetim sildi
  await q(`update public.site_charges set amount = 25000 where unit_id = $1 and month = '2026-03' and kind = 'kira'`, [b5]);   // elle
  await q(`update public.site_units set rent = 50000 where id = $1`, [b5]);
  await q(`update public.site_units set aidat = 1800 where id = $1`, [s1]);
  await as(null);
  expect(await run('2026-02-27')).toBe(2);   // yalnız U-2'nin iki kaydı yeni yazılır
  expect(await rows(avm)).toEqual([
    { no: 'U-1', kind: 'kira', a: 40000, d: '2026-03-12' },
    { no: 'U-1', kind: 'ortak_gider', a: 3100, d: '2026-03-10' },
    { no: 'U-2', kind: 'kira', a: 31000, d: '2026-03-05' },
    { no: 'U-2', kind: 'ortak_gider', a: 3100, d: '2026-03-10' },
    { no: 'U-4', kind: 'ortak_gider', a: 3100, d: '2026-03-10' },     // silinen kira yeniden yazılmadı
    { no: 'U-5', kind: 'kira', a: 25000, d: '2026-03-05' },           // elle değişen tutar korundu
    { no: 'U-5', kind: 'ortak_gider', a: 3100, d: '2026-03-10' }
  ]);
  expect(await rows(site)).toEqual([{ no: '1', kind: 'aidat', a: 1800, d: '2026-03-05' }]);
  expect(await run('2026-02-28')).toBe(0);   // ikinci çalıştırma bir şey değiştirmez
  expect((await rows(avm)).length).toBe(7);
});

test('1 Mart: son değişiklik uygulanır; dekontu gelen kayda dokunulmaz; 2 Marttan sonra ay sabit', async () => {
  await as(M);
  const [{ id }] = await q(`select id from public.site_charges where unit_id = $1 and month = '2026-03' and kind = 'kira'`, [b2]);
  await q(`update public.site_charges set receipt_path = 'site/d.pdf', status = 'review', paid_amount = 31000 where id = $1`, [id]);
  await q(`update public.site_units set rent = 33000 where id = $1`, [b2]);
  await q(`update public.site_units set aidat = 3500 where id = $1`, [b2]);
  await as(null);
  await run('2026-03-01');
  const u2 = (await rows(avm)).filter((r) => r.no === 'U-2').map((r) => [r.kind, r.a]);
  expect(u2).toEqual([['kira', 31000], ['ortak_gider', 3500]]);   // dekontu gelen kira aynı, ortak gider güncellendi
  await as(M);
  await q(`update public.site_units set aidat = 9999 where id = $1`, [b2]);
  await as(null);
  await run('2026-03-02');
  expect((await rows(avm)).find((r) => r.no === 'U-2' && r.kind === 'ortak_gider').a).toBe(3500);
});

test('sözleşme sonradan ay ortasında bitirilirse kıst tutara iner; tekrar uygun olan birim yeniden yazılır', async () => {
  await as(M);
  await q(`update public.site_units set lease_end = '2026-04-10' where id = $1`, [b1]);
  await q(`update public.site_units set lease_end = null where id = $1`, [b3]);
  await as(null);
  await run('2026-03-25');                                                    // Nisan yazılır
  await as(M);
  await q(`update public.site_units set lease_end = '2026-04-15' where id = $1`, [b1]);
  await as(null);
  await run('2026-03-28');
  const apr = await q(`select u.no, c.kind, c.amount::float a from public.site_charges c join public.site_units u on u.id = c.unit_id
    where c.org_id = $1 and c.month = '2026-04' and u.no in ('U-1', 'U-3') order by u.no, c.kind`, [avm]);
  expect(apr).toEqual([{ no: 'U-1', kind: 'kira', a: 20000 }, { no: 'U-1', kind: 'ortak_gider', a: 1550 },   // 40.000 × 15/30
                       { no: 'U-3', kind: 'kira', a: 31000 }, { no: 'U-3', kind: 'ortak_gider', a: 3100 }]);
});

test('döviz cinsi değişirse kayıt yeni kurla güncellenir', async () => {
  await as(null);
  await db.exec(`insert into public.fx_rates (day, currency, sell) values ('2026-03-28', 'USD', 40) on conflict do nothing`);
  await as(M);
  await q(`update public.site_units set rent = 1000, currency = 'USD', vat = true where id = $1`, [b3]);
  await as(null);
  await run('2026-03-28');
  const [r] = await q(`select amount::float a, currency, orig_amount::float o, fx::float f from public.site_charges where unit_id = $1 and month = '2026-04' and kind = 'kira'`, [b3]);
  expect(r).toEqual({ a: 48000, currency: 'USD', o: 1000, f: 40 });   // 1.000 × 40 × 1,20
});

test('bu migration öncesi yazılmış ay: yönetimin sildiği kayıt yeniden yazılmaz', async () => {
  await as(null);
  await db.exec(`delete from public.site_auto_written where month = '2026-04'`);   // eski işin yazdığı ay: not yok
  await as(M);
  await q(`delete from public.site_charges where unit_id = $1 and month = '2026-04' and kind = 'ortak_gider'`, [b3]);
  await as(null);
  expect(await run('2026-03-29')).toBe(0);
  expect((await q(`select count(*)::int n from public.site_charges where unit_id = $1 and month = '2026-04' and kind = 'ortak_gider'`, [b3]))[0].n).toBe(0);
});

test('not tablosu istemciye kapalı', async () => {
  await as(M);
  expect(await tryCall(db, `select * from public.site_auto_written`)).toMatch(/permission denied/);
  await as(null);
});
