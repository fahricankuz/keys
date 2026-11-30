// Kira karnesi (migration kira_karnesi, Aşama 4): dönem kapanınca dönemin kiracısına karne ve bir kez e-posta; içerik yalnız gerçekler
// (onaylı kira ödemeleri, zamanında oranı, ortalama gecikme, depozito sonucu; mülk sahibi yorumu yok); karneyi yalnız kiracı görür,
// mülk sahibi ve yabancı göremez; kodla herkese açık doğrulanır; eski dönemlerde isteğe bağlı oluşur (e-posta yok); arşiv silinince kalır. PGlite.
import { test, expect } from '@playwright/test';
import { newDb, tryCall, ID } from './db-helpers.mjs';

let db, as, q, tid, code;
const reset = () => as(null);
const n = async (sql, params) => Number((await q(sql, params))[0].n);

test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => {
  ({ db, as, q } = await newDb());
  // Ödeme günü her ayın 5'i. Ocak ve Mart zamanında; Şubat 5 gün, Nisan 7 gün gecikmeli; Mayıs onay bekliyor (sayılmaz).
  await as(ID.T);
  for (const m of ['2025-01', '2025-02', '2025-03', '2025-04', '2025-05'])
    await q(`insert into public.payments (property_id, month, kind, status, amount) values ('p1', $1, 'kira', 'review', 30000)`, [m]);
  await as(ID.L);
  for (const [m, d] of [['2025-01', '2025-01-03'], ['2025-02', '2025-02-10'], ['2025-03', '2025-03-05'], ['2025-04', '2025-04-12']])
    await q(`update public.payments set status = 'approved', paid_on = $2 where property_id = 'p1' and month = $1 and kind = 'kira'`, [m, d]);
  await reset();
  await q(`update public.property_shared set move_out = '{"date":"2025-06-30","deductions":[{"label":"Boya","amount":2000}],"tenantOk":true,"landlordOk":true,"refunded":{"amount":58000,"date":"2025-07-05"}}'::jsonb
           where property_id = 'p1'`);
  await q(`update public.properties set deposit = 60000 where id = 'p1'`);
  [{ id: tid }] = await q(`select id from public.tenancies where property_id = 'p1' and status = 'open'`);
});

test('açık dönemde karne yok; dönem kapanınca kiracıya karne oluşur ve bir kez e-posta kuyruğa girer', async () => {
  await as(ID.T);
  expect((await q(`select public.tenancy_karne($1) k`, [tid]))[0].k).toBeNull();
  await as(ID.L);
  await q(`select public.tenancy_close('p1')`);
  await reset();
  const rows = await q(`select code, tenant_id, kind, tenancy_id from public.rent_certificates where kind = 'karne'`);
  expect(rows).toHaveLength(1);
  expect(rows[0]).toMatchObject({ tenant_id: ID.T, kind: 'karne', tenancy_id: tid });
  code = rows[0].code;
  const mail = await q(`select to_email, data from public.mail_outbox where kind = 'kira_karnesi'`);
  expect(mail).toHaveLength(1);
  expect(mail[0].to_email).toBe('kiraci@ornek.com');
  expect(mail[0].data).toMatchObject({ code, property: 'Moda', months: 4, on_time_rate: 50 });
});

test('içerik yalnız gerçekler: ödenen ay, zamanında oranı, ortalama gecikme, depozito sonucu; mülk sahibi yorumu yok', async () => {
  await as(ID.T);
  const [{ k }] = await q(`select public.tenancy_karne($1) k`, [tid]);
  expect(k.code).toBe(code);                                         // aynı karne (ikinci kez oluşmaz)
  expect(k).toMatchObject({ type: 'karne', property: 'Moda', from: '2025-01', to: '2025-06', started_on: '2025-01-01', ended_on: '2025-06-30',
    months: 4, on_time: 2, on_time_rate: 50, late: 2, total: 120000, landlord: 'Ev S.' });
  expect(Number(k.avg_delay)).toBe(6);                               // (5 + 7) / 2
  expect(k.deposit).toEqual({ status: 'kesinti', taken: 60000, refunded: 58000, refunded_on: '2025-07-05', deducted: 2000 });
  expect(k.rows.map((r) => [r.month, r.on_time, r.delay])).toEqual([['2025-01', true, 0], ['2025-02', false, 5], ['2025-03', true, 0], ['2025-04', false, 7]]);
  expect(Object.keys(k).filter((x) => /comment|yorum|note|rating|puan/i.test(x))).toEqual([]);
  await reset();
  expect(await n(`select count(*) n from public.mail_outbox where kind = 'kira_karnesi'`)).toBe(1);   // istek e-posta göndermez
});

test('karneyi yalnız kiracı görür: mülk sahibi ve yabancı göremez, iç işlevler doğrudan çağrılamaz', async () => {
  await as(ID.T);
  expect(await n(`select count(*) n from public.rent_certificates where kind = 'karne'`)).toBe(1);
  for (const who of [ID.L, ID.X, ID.L2]) {
    await as(who);
    expect((await q(`select public.tenancy_karne($1) k`, [tid]))[0].k, who).toBeNull();
    expect(await n(`select count(*) n from public.rent_certificates where kind = 'karne'`), who).toBe(0);
  }
  await as(ID.T);
  expect(await tryCall(db, `select public.karne_issue($1, $2, true)`, [tid, ID.T])).toMatch(/permission denied/);
  expect(await tryCall(db, `select public.karne_data($1, $2)`, [tid, ID.T])).toMatch(/permission denied/);
});

test('kodla herkese açık doğrulama karnenin içeriğini döner', async () => {
  await as(null, true);
  const [{ v }] = await q(`select public.verify_rent_certificate($1) v`, [code.toLowerCase()]);
  expect(v).toMatchObject({ type: 'karne', code, months: 4, on_time_rate: 50, deposit: { status: 'kesinti' } });
});

test('eski dönem: karne yoksa kiracı arşivini açınca oluşur ve e-posta gitmez; arşiv silinince karne kalır', async () => {
  await reset();
  await q(`delete from public.rent_certificates where kind = 'karne'`);
  await q(`delete from public.mail_outbox where kind = 'kira_karnesi'`);
  await as(ID.T);
  const [{ k }] = await q(`select public.tenancy_karne($1) k`, [tid]);
  expect(k).toMatchObject({ type: 'karne', months: 4 });
  expect(k.code).not.toBe(code);
  await reset();
  expect(await n(`select count(*) n from public.mail_outbox where kind = 'kira_karnesi'`)).toBe(0);
  await q(`select public.tenancy_archive_delete($1)`, [tid]);
  expect(await n(`select count(*) n from public.rent_certificates where kind = 'karne' and tenancy_id = $1`, [tid])).toBe(1);
});

test('iade kaydı yoksa depozito "kayıt yok"; depozito alınmadıysa "yok"', async () => {
  await reset();
  const [{ id: t2 }] = await q(`insert into public.tenancies (property_id, started_on, ended_on, status, closed_at, deposit_start, move_out)
                                values ('p2', '2024-01-01', '2024-12-31', 'open', null, 40000, '{"deductions":[]}'::jsonb) returning id`);
  await q(`insert into public.tenancy_members (tenancy_id, user_id) values ($1, $2)`, [t2, ID.X]);
  await q(`update public.tenancies set status = 'closed', closed_at = now() where id = $1`, [t2]);
  const [{ d }] = await q(`select data->'deposit' d from public.rent_certificates where tenancy_id = $1 and kind = 'karne'`, [t2]);
  expect(d).toMatchObject({ status: 'kayit_yok', taken: 40000, refunded: null });
  await q(`update public.tenancies set deposit_start = 0 where id = $1`, [t2]);
  const [{ k }] = await q(`select public.karne_data($1, $2) k`, [t2, ID.X]);
  expect(k.deposit.status).toBe('yok');
});
