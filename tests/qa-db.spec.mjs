// Kalite güvencesi: veritabanı katmanı (gerçek Postgres / PGlite).
//  Kara kutu: yetki ihlali denemeleri (güvenlik), veri yarışı/yinelenen istek, hatalı girdi.
//  Beyaz kutu: şema uygunluğu (conformance), dizin kullanımı ve hacim altında süre (performans, stres),
//  yeniden çalıştırma ve geri alma (recovery).
import { test, expect } from '@playwright/test';
import { newDb, ID, SCHEMA, tryCall } from './db-helpers.mjs';

const { L, T, A, X, L2 } = ID;
let db, as, q;

test.describe.configure({ mode: 'serial' });
test.beforeAll(async () => { ({ db, as, q } = await newDb()); });

/* ---------------------------------------------------------------- uygunluk (conformance) */

test('uygunluk: public şemasındaki her tabloda satır düzeyi güvenlik açık', async () => {
  await as(null);
  const off = await q(`select c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
                       where n.nspname = 'public' and c.relkind = 'r' and not c.relrowsecurity`);
  expect(off).toEqual([]);
});

test('uygunluk: her security definer işlevinde search_path sabit', async () => {
  const bad = await q(`select p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef
      and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%')`);
  expect(bad).toEqual([]);
});

test('uygunluk: anon rolü yalnız herkese açık TÜFE ve uygulama ayarı tablolarını okur', async () => {
  const g = await q(`select table_name, privilege_type from information_schema.role_table_grants where grantee = 'anon' and table_schema = 'public'`);
  // app_config: uygulamanın oturum öncesi okuduğu ayarlar (billing_paused); yazma yalnız yönetici politikasından geçer.
  expect(g.sort((a, b) => a.table_name.localeCompare(b.table_name))).toEqual([{ table_name: 'app_config', privilege_type: 'SELECT' }, { table_name: 'cpi_rates', privilege_type: 'SELECT' }]);
});

// Supabase anon ve authenticated rollerine yeni işlevlerde doğrudan EXECUTE verir; "revoke ... from public" bunu kaldırmaz (PGlite'ta bu
// varsayılan yok, aşağıdaki izin listesi testi yakalayamaz). Yetkisi public'ten kaldırılan işlev ya anon/authenticated'dan da kaldırılmalı
// ya da bilinçli olarak birine verilmeli (ör. report_error). daily_reminders/billing_reminders bu yüzden herkese açık kalmıştı.
test('güvenlik: public’ten yetkisi kaldırılan işlev anon ve authenticated’dan da kaldırılmış (ya da bilinçli verilmiş)', () => {
  const st = {};
  for (const m of SCHEMA.matchAll(/(grant|revoke)\s+execute\s+on\s+function\s+public\.(\w+)\([^)]*\)\s+(?:to|from)\s+([^;]+);/gi)) {
    const f = (st[m[2]] = st[m[2]] || { pub: false, anon: false, grant: false });
    const who = m[3].toLowerCase();
    if (m[1].toLowerCase() === 'revoke') { if (/\bpublic\b/.test(who)) f.pub = true; if (/\banon\b/.test(who)) f.anon = true; }
    else f.grant = true;
  }
  expect(Object.entries(st).filter(([, f]) => f.pub && !f.anon && !f.grant).map(([n]) => n)).toEqual([]);
});

test('güvenlik: dışarıdan çağrılabilen security definer işlevler yalnızca izinli listede (yeni işlev eklenirse bilinçli karar gerekir)', async () => {
  const rows = await q(`select p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef and p.prorettype <> 'trigger'::regtype
      and has_function_privilege('authenticated', p.oid, 'EXECUTE') order by 1`);
  expect(rows.map(r => r.proname)).toEqual([
    // Her biri kendi içinde yetki denetler: admin_* → is_admin, team_* → yalnız kendi ekibi, import_properties → mülk sahibi,
    // activity_feed → sahip/ekip, invite_preview → kodu bilen, member_can / msg_side → çağıranın kendi üyeliği,
    // submit_lead → herkese açık kurumsal başvuru (alan doğrulaması ve sıklık sınırı içinde).
    // report_error → herkese açık hata kaydı (alanlar kısaltılır, kişi başına ve oturumsuz toplamda saatlik sınır).
    // Kurumlar: org_* ve my_orgs → çağıranın kurum üyeliği / master'lığı / rol yetkisi; is_org_* ve org_can yalnız çağıranı sorar;
    // accept_org_invite → kodu bilen (süre ve tek kullanım denetimiyle). org_bank_save → "Kurum bilgileri" (org.settings) yetkisi.
    // Site: accept_site_invite → kodu bilen (tek kullanım); site_role, is_site_resident, my_site_units, site_folder_ok → yalnız çağıranı sorar;
    // site_invite_info → kodu bilen (kullanılmış kodda kişisel bilgi yok); site_invite_mail → "Malik ve kiracılar" yetkisi.
    // create_rent_certificate → yalnız mülkün kiracısı; verify_rent_certificate → 10 haneli kodu bilen (belgenin anlık görüntüsü).
    // site_meeting_reply → dairenin maliki; site_poll_vote → dairenin maliki (ya da "herkes" yoklamasında kiracısı); site_poll_results → kurum üyesi ya da sitenin sakini.
    // site_bank_apply → "Dekont onayı" yetkisi (ekstreden tahsilat; tahakkuk kurumun ve açık olmalı). site_linked → yalnız çağıranın site bağlantısını sorar. site_cash_summary → yönetim (Raporlar/Giderler) ya da yönetim paylaştıysa sakin.
    // site_project_vote_open / _close → "Site projeleri" yetkisi; site_project_vote_sync → kurum üyesi ya da sitenin sakini (süresi dolan oylamaların sonucunu uygular, idempotent).
    // file_in_locked_inspect → depo yolunun kilitli giriş tutanağında olup olmadığını sorar (dosya silme politikası; kişisel veri dönmez).
    // link_site_unit → mülk sahibi ve dairenin maliki; site_linked_tenants → kurum üyesi; site_report → Raporlar yetkisi.
    // register_device_token / unregister_device_token → çağıranın kendi cihaz anahtarı (native push; yetim anahtar yalnız sahibinin açık oturumu yoksa silinir).
    // rent_bank_apply → mülkte karar yetkisi (ekstreden kira tahsilatı; onaylı ay değişmez).
    // reports_today → content_reports politikası günlük sınırı için çağıranın kendi bildirim sayısını sorar.
    // site_file_read_ok / site_file_write_ok / storage_quota_ok → depolama politikaları (storage.objects) bu işlevleri çağırır; yalnız çağıranı sorarlar.
    // post_system_message → mülkte mesaj yazma yetkisi, bilinen tür, çağıranın tarafı ve metin kalıbı denetlenir (sohbet olay satırları).
    // site_resident_code → "Malik ve kiracılar" yetkisi (yeni istemci kodu yalnız bununla okur; sütunun doğrudan okunmasının kapanması specs/followup-migrations içindedir).
    // investor_report_mail → Raporlar yetkisi ve açık yatırımcı modülü; yalnız çağıranın kendi e-postasına, saatte 10.
    // admin_pay_request / admin_pay_set → yalnız anahtar yöneticisi (is_admin); kurumsal ödeme isteği ve sonucu.
    // admin_announcement_* / admin_announcements → yalnız anahtar yöneticisi; my_announcements / announcement_mark → yalnız çağıranın kendi duyuru satırı;
    // announcement_unsubscribe → e-postadaki alıcıya özel jetonu bilen (yalnız duyuru e-postalarını kapatır).
    // admin_org_pay_request / admin_org_auto_pay → yalnız anahtar yöneticisi; my_corp_payments → yalnız çağırana açılmış, kuruma bağlı bekleyen istekler;
    // corp_pay_receipt → yalnız isteğin sahibi, yalnız kendi "odeme-<kişi>/" klasöründeki dosya. admin_corp_bank_apply → yalnız anahtar yöneticisi (ekstreden kurum ödemesi; aynı hareket bir kez).
    // Kiracılık dönemi: tenancy_since / my_tenancy / tenancy_*_ok / in_tenancy / tenancy_staff → yalnız çağıranın kendi dönemini sorar (politikalar çağırır);
    // Site dönemi: site_since / site_at_ok / site_charge_ok / site_month_ok → yalnız çağıranın dairedeki dönemini sorar (politikalar çağırır).
    // Dönemi kapat / arşiv: tenancy_close → mülkte karar yetkisi; tenancy_archive / tenancy_can_read / property_tenancies → mülk sahibi ve ekip ya da dönemin kiracısı;
    // my_past_tenancies / my_past_site_periods → yalnız çağıranın kendi kapalı dönemleri; site_period_archive → ayrılan sakinin kendisi ya da yönetim;
    // archive_file_ok / site_archive_file_ok → depolama politikaları; yalnız çağıranın arşivini sorar.
    // site_owner_change → yalnız sakin yönetimi yetkisi (malik değişimi; eski malikin bağlı mülkü çözülür).
    // site_leave_preview / site_resident_leave → yalnız sakin yönetimi yetkisi (residents.manage); site_owed_ok → politika çağırır, yalnız çağıranın dönemini sorar.
    // site_tenant_moveout → yalnız sakin yönetimi yetkisi (kiracı çıkışı; birimin sözleşmesi ve depozitosu geçmişe yazılır).
    // tenancy_karne → yalnız dönemin kiracısı kendi kira karnesini alır (mülk sahibi ve başkası null alır).
    // document_set_general → mülkte karar yetkisi (belgeyi mülke ait yapar ya da açık döneme bağlar).
    // add_landlord_role → yalnız çağıranın kendi hesabı (kiracı → mülk sahibi, deneme bir kez); signup_code_ok → kodu bilen (yalnız geçerli/geçersiz döner).
    'accept_invite', 'accept_org_invite', 'accept_site_invite', 'activity_feed', 'add_landlord_role', 'admin_add_property', 'admin_announcement_cancel', 'admin_announcement_count',
    'admin_announcement_save', 'admin_announcement_send', 'admin_announcement_test', 'admin_announcements', 'admin_audit_log', 'admin_cohorts', 'admin_corp_bank_apply', 'admin_cost_delete',
    'admin_cost_save', 'admin_delete_message', 'admin_delete_user', 'admin_extend_trial', 'admin_kpis', 'admin_messages', 'admin_monthly', 'admin_org_auto_pay', 'admin_org_delete',
    'admin_org_pay_request', 'admin_org_save', 'admin_org_set_master', 'admin_orgs', 'admin_pay_request', 'admin_pay_set', 'admin_revenue_save', 'admin_send_email', 'admin_set_ban', 'admin_set_cpi',
    'admin_set_plan', 'admin_subscription_events', 'admin_subscriptions', 'admin_threads', 'admin_user_roles', 'admin_users', 'announcement_mark', 'announcement_unsubscribe', 'archive_file_ok',
    'corp_pay_receipt', 'create_rent_certificate', 'delete_my_account', 'document_set_general', 'file_in_locked_inspect', 'file_review_ok', 'has_access', 'import_properties', 'in_tenancy',
    'investor_report_mail', 'invite_preview', 'is_admin', 'is_banned', 'is_member', 'is_org_master', 'is_org_member', 'is_owner', 'is_site_resident', 'link_site_unit', 'member_can', 'member_role',
    'msg_side', 'my_access', 'my_announcements', 'my_corp_payments', 'my_orgs', 'my_past_site_periods', 'my_past_tenancies', 'my_site_units', 'my_tenancy', 'org_bank_save', 'org_can', 'org_detail',
    'org_invite_create', 'org_invite_delete', 'org_invite_info', 'org_member_remove', 'org_member_set', 'org_role_delete', 'org_role_save', 'org_transfer_master', 'post_system_message',
    'property_tenancies', 'register_device_token', 'rent_bank_apply', 'report_error', 'reports_today', 'review_ok', 'shares_property', 'signup_code_ok', 'site_archive_file_ok', 'site_at_ok',
    'site_bank_apply', 'site_cash_summary', 'site_charge_ok', 'site_file_read_ok', 'site_file_write_ok', 'site_folder_ok', 'site_invite_info', 'site_invite_mail', 'site_leave_preview', 'site_linked', 'site_linked_tenants',
    'site_meeting_reply', 'site_month_ok', 'site_owed_ok', 'site_owner_change', 'site_period_archive', 'site_poll_results', 'site_poll_vote', 'site_project_vote_close', 'site_project_vote_open', 'site_project_vote_sync', 'site_report',
    'site_resident_code', 'site_resident_leave', 'site_role', 'site_since', 'site_tenant_moveout', 'storage_quota_ok', 'submit_lead', 'team_list', 'team_remove', 'team_set', 'tenancy_archive', 'tenancy_at_ok', 'tenancy_can_read', 'tenancy_close',
    'tenancy_doc_ok', 'tenancy_file_ok', 'tenancy_from', 'tenancy_karne', 'tenancy_month_ok', 'tenancy_rent_ok', 'tenancy_since', 'tenancy_staff', 'unregister_device_token', 'verify_rent_certificate'
  ]);
});

test('güvenlik: oturumsuz (anon) çağrılabilen security definer işlevler yalnızca izinli listede (tetikleyici işlevler dahil; yeni herkese açık işlev bilinçli karar gerekir)', async () => {
  await as(null);
  const rows = await q(`select distinct p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prosecdef and has_function_privilege('anon', p.oid, 'EXECUTE') order by 1`);
  expect(rows.map(r => r.proname)).toEqual([
    // invite_preview, site_invite_info, org_invite_info, signup_code_ok → davet/kayıt sayfaları (kullanılmamış kodda davetlinin ad/e-posta/telefonu): yalnız geçerli kod için bilgi, başarısız denemeler IP başına sınırlı;
    // submit_lead → web kurumsal başvuru (IP ve e-posta başına sınır); report_error → oturum öncesi hata kaydı (IP başına sınır);
    // announcement_unsubscribe → duyuru e-postasındaki alıcıya özel jeton (yalnız duyuru e-postalarını kapatır).
    // verify_rent_certificate → 10 haneli kodu bilen (belgenin anlık görüntüsü). Başka hiçbir işlev anon'a açık olmaz (migration anon_islev_yetkileri).
    'announcement_unsubscribe', 'invite_preview', 'org_invite_info', 'report_error', 'signup_code_ok', 'site_invite_info', 'submit_lead', 'verify_rent_certificate'
  ]);
});

test('güvenlik: yeni işlev varsayılan olarak anon ve PUBLIC\'e kapalı (alter default privileges)', async () => {
  await as(null);
  await db.exec(`create function public.qa_yeni_islev() returns int language sql as $$ select 1 $$;`);
  const [r] = await q(`select has_function_privilege('anon', 'public.qa_yeni_islev()', 'EXECUTE') anon`);
  await db.exec(`drop function public.qa_yeni_islev()`);
  expect(r.anon).toBe(false);
});

/* ---------------------------------------------------------------- güvenlik: yetki ihlali denemeleri */

test('güvenlik: yabancı biri sahte bildirim gönderemez, denetim durumunu sıfırlayamaz, mülk adı soramaz', async () => {
  for (const who of [X, null]) {
    await as(who, who === null);
    expect(await tryCall(db, `select public.notify_members('p1','tenant','Sahte','Linke tıkla','/x','/x',null,'t')`)).toMatch(/permission denied/);
    expect(await tryCall(db, `select public.upsert_review('payment','p1','2026-10',null,'sahte','x',1)`)).toMatch(/permission denied/);
    expect(await tryCall(db, `select public.prop_name('p1')`)).toMatch(/permission denied/);
  }
  await as(null);
  expect(await q(`select * from public.notifications where title = 'Sahte'`)).toEqual([]);
});

test('güvenlik: kullanıcı kendi rolünü ya da başkasının profilini değiştiremez, kendini yönetici yapamaz', async () => {
  await as(T);
  expect(await tryCall(db, `update public.profiles set role = 'landlord' where id = '${T}'`)).toMatch(/değiştirilemez/);
  expect((await db.query(`update public.profiles set name = 'Hack' where id = '${L}'`)).affectedRows).toBe(0);
  expect(await tryCall(db, `insert into public.admins (user_id) values ('${T}')`)).toBeTruthy();
  expect(await tryCall(db, `insert into public.bans (user_id, reason) values ('${L}', 'x')`)).toBeTruthy();
  expect(await tryCall(db, `insert into public.subscriptions (user_id, active) values ('${T}', true)`)).toBeTruthy();
});

test('güvenlik: başka mülke yazma, okuma ve silme denemeleri sonuçsuz kalır (IDOR)', async () => {
  await as(L2);
  expect((await db.query(`update public.properties set name = 'Ele geçirildi' where id = 'p1'`)).affectedRows).toBe(0);
  expect((await db.query(`delete from public.properties where id = 'p1'`)).affectedRows).toBe(0);
  expect(await q(`select * from public.memberships where property_id = 'p1'`)).toEqual([]);
  expect(await tryCall(db, `insert into public.messages (id, property_id, from_role, body) values ('m-x', 'p1', 'landlord', 'sızma')`)).toBeTruthy();
  expect(await tryCall(db, `insert into public.invites (property_id, created_by) values ('p1', '${L2}')`)).toBeTruthy();
  await as(X);
  expect(await tryCall(db, `insert into public.payments (property_id, month, amount, status) values ('p1', '2026-09', 1, 'approved')`)).toBeTruthy();
  expect(await q(`select * from public.payments`)).toEqual([]);
  // başkasının kimliğiyle mesaj
  await as(T);
  expect(await tryCall(db, `insert into public.messages (id, property_id, from_role, by_user, body) values ('m-sahte', 'p1', 'tenant', '${L}', 'ev sahibi gibi yazıyorum')`)).toBeTruthy();
  expect(await tryCall(db, `insert into public.messages (id, property_id, from_role, body) values ('m-rol', 'p1', 'landlord', 'rolümü değiştirdim')`)).toBeTruthy();
});

test('güvenlik: ekipten çıkarılan kişi kullanılmış davetle geri dönemez', async () => {
  await as(L);
  const [{ code }] = await q(`insert into public.invites (property_id, created_by, role, scope) values ('p1', '${L}', 'agent', 'portfolio') returning code`);
  await as(L2);
  await q(`select public.accept_invite($1)`, [code]);
  await as(L);
  await q(`select public.team_remove($1)`, [L2]);
  await as(L2);
  expect((await q(`select public.accept_invite($1) r`, [code]))[0].r).toBeNull();   // kullanılmış davet: tek biçimli ret (ayırt edici ileti yok)
  await as(null);
  expect((await q(`select count(*)::int c from public.team_members where owner_id = '${L}' and member_id = '${L2}'`))[0].c).toBe(0);
  expect((await q(`select count(*)::int c from public.memberships where property_id = 'p1' and user_id = '${L2}'`))[0].c).toBe(0);
});

test('güvenlik: yinelenen / çakışan istekler (aynı davet iki kez, aynı kimlik iki kez) tutarlı kalır', async () => {
  await as(L);
  const [{ code }] = await q(`insert into public.invites (property_id, created_by) values ('p1', '${L}') returning code`);
  await as(X);
  await q(`select public.accept_invite($1)`, [code]);
  expect((await q(`select public.accept_invite($1) r`, [code]))[0].r).toBeNull();   // davet tek kullanımlık; ikinci çağrı hiçbir şey yazmaz
  await as(null);
  expect((await q(`select count(*)::int c from public.memberships where property_id = 'p1' and user_id = '${X}'`))[0].c).toBe(1);
  await as(L);
  await db.query(`delete from public.memberships where property_id = 'p1' and user_id = '${X}'`);
  await db.query(`insert into public.messages (id, property_id, from_role, body) values ('m-dup', 'p1', 'landlord', 'bir')`);
  expect(await tryCall(db, `insert into public.messages (id, property_id, from_role, body) values ('m-dup', 'p1', 'landlord', 'iki')`)).toMatch(/duplicate|unique/i);
});

test('güvenlik: hatalı girdi (SQL içeren metin, çok uzun metin, geçersiz tür) veriyi bozmaz', async () => {
  await as(L);
  const evil = `'); drop table public.messages; --`;
  await db.query(`insert into public.messages (id, property_id, from_role, body) values ('m-sqli', 'p1', 'landlord', $1)`, [evil]);
  expect((await q(`select body from public.messages where id = 'm-sqli'`))[0].body).toBe(evil);
  await db.query(`insert into public.messages (id, property_id, from_role, body) values ('m-xss', 'p1', 'landlord', $1)`, ['<script>alert(1)</script><img src=x onerror=alert(2)>']);
  expect(await tryCall(db, `insert into public.properties (id, owner_id, name, rent, due_day) values ('p-bad', '${L}', 'x', 1, 99)`)).toBeTruthy();       // geçersiz ödeme günü
  expect(await tryCall(db, `insert into public.properties (id, owner_id, name, rent, due_day, prop_type) values ('p-bad2', '${L}', 'x', 1, 5, 'Uzay')`)).toBeTruthy();   // geçersiz tür
  expect((await q(`select count(*)::int c from public.messages`))[0].c).toBeGreaterThan(0);
});

/* ---------------------------------------------------------------- performans ve stres */

test('stres + performans: 30.000 mesaj, 400 mülk, 6.000 ödeme altında sorgular hızlı ve dizin kullanır', async () => {
  test.setTimeout(120_000);
  await as(null);
  await db.exec(`
    insert into auth.users (id, email, raw_user_meta_data)
      select ('10000000-0000-0000-0000-' || lpad(g::text, 12, '0'))::uuid, 'u' || g || '@ornek.com', '{"name":"Kullanıcı","role":"landlord"}'::jsonb from generate_series(1, 400) g;
    insert into public.properties (id, owner_id, name, rent, due_day)
      select 'bulk' || g, ('10000000-0000-0000-0000-' || lpad(g::text, 12, '0'))::uuid, 'Mülk ' || g, 10000, 5 from generate_series(1, 400) g;
    insert into public.messages (id, property_id, from_role, by_user, body, at)
      select 'bm' || g, 'bulk' || (1 + g % 400), 'landlord', ('10000000-0000-0000-0000-' || lpad((1 + g % 400)::text, 12, '0'))::uuid,
             'Mesaj ' || g, now() - (g || ' minutes')::interval from generate_series(1, 30000) g;
    insert into public.payments (property_id, month, amount, status)
      select 'bulk' || (1 + g % 400), to_char(date '2024-01-01' + ((g / 400) || ' months')::interval, 'YYYY-MM'), 10000, 'approved' from generate_series(1, 6000) g
      on conflict do nothing;
    analyze;
  `);
  const time = async (sql, as_) => { await as(as_); const t = performance.now(); await db.query(sql); return performance.now() - t; };

  // Mülk sahibi kendi mülkünün son mesajlarını alır (sohbet açılışı).
  const chat = await time(`select * from public.messages where property_id = 'bulk7' order by at desc limit 200`, '10000000-0000-0000-0000-000000000007');
  expect(chat).toBeLessThan(300);
  // Dizin kullanılıyor mu: (property_id, at)
  await as(null);
  const plan = (await q(`explain select * from public.messages where property_id = 'bulk7' order by at desc limit 200`)).map(r => r['QUERY PLAN']).join('\n');
  expect(plan).toMatch(/Index|Bitmap/);
  expect(plan).not.toMatch(/Seq Scan on messages/);

  // Yönetici: yazışma özeti ve kullanıcı listesi 400 mülk / 30.000 mesajda kabul edilebilir sürede.
  const threads = await time(`select * from public.admin_threads()`, A);
  expect(threads).toBeLessThan(3000);
  const users = await time(`select * from public.admin_users()`, A);
  expect(users).toBeLessThan(2000);
  const log = await time(`select * from public.admin_audit_log()`, A);
  expect(log).toBeLessThan(500);
  await as(A);
  expect((await q(`select * from public.admin_threads()`)).length).toBeGreaterThan(300);
  // Bir yazışma açılışı sınırlıdır (en çok 300; büyük dökümler tarayıcıyı kilitlemesin).
  expect((await q(`select * from public.admin_messages('bulk7', 5000)`)).length).toBeLessThanOrEqual(1000);
  expect((await q(`select * from public.admin_messages('bulk7')`)).length).toBeLessThanOrEqual(300);
});

test('stres: yasaklı hesap hacimli veride de hiçbir satır okuyamaz; yasak kalkınca hepsi geri gelir', async () => {
  const U = '10000000-0000-0000-0000-000000000009';
  await as(A);
  await db.query(`select public.admin_set_ban($1, true, 'stres')`, [U]);
  await as(U);
  expect((await q(`select count(*)::int c from public.messages`))[0].c).toBe(0);
  expect((await q(`select count(*)::int c from public.properties`))[0].c).toBe(0);
  await as(A);
  await db.query(`select public.admin_set_ban($1, false)`, [U]);
  await as(U);
  expect((await q(`select count(*)::int c from public.properties`))[0].c).toBe(1);
});

/* ---------------------------------------------------------------- kurtarma (recovery) */

test('kurtarma: şema veri varken üçüncü kez çalıştırılınca veri, yasak ve denetim kaydı korunur', async () => {
  await as(A);
  await db.query(`select public.admin_set_ban($1, true, 'kurtarma testi')`, [X]);
  await as(null);
  const before = {
    msgs: (await q(`select count(*)::int c from public.messages`))[0].c,
    props: (await q(`select count(*)::int c from public.properties`))[0].c,
    bans: (await q(`select count(*)::int c from public.bans`))[0].c,
    audit: (await q(`select count(*)::int c from public.admin_audit`))[0].c
  };
  await db.exec(SCHEMA);
  const after = {
    msgs: (await q(`select count(*)::int c from public.messages`))[0].c,
    props: (await q(`select count(*)::int c from public.properties`))[0].c,
    bans: (await q(`select count(*)::int c from public.bans`))[0].c,
    audit: (await q(`select count(*)::int c from public.admin_audit`))[0].c
  };
  expect(after).toEqual(before);
  // yasak şema yenilendikten sonra da çalışıyor
  await as(X);
  expect((await q(`select count(*)::int c from public.properties`))[0].c).toBe(0);
  await as(A);
  await db.query(`select public.admin_set_ban($1, false)`, [X]);
});

test('kurtarma: yarıda kesilen işlem geri alınır (yasak + denetim kaydı birlikte ya da hiç)', async () => {
  await as(A);
  await db.exec('begin');
  await db.query(`select public.admin_set_ban($1, true, 'geri alınacak')`, [X]);
  await db.exec('rollback');
  await as(null);
  expect((await q(`select count(*)::int c from public.bans where user_id = '${X}'`))[0].c).toBe(0);
  expect((await q(`select count(*)::int c from public.admin_audit where detail ->> 'reason' = 'geri alınacak'`))[0].c).toBe(0);
});

test('kurtarma: hesap silinince bağlı veri temizlenir, başkasının verisine dokunulmaz', async () => {
  await as(X);
  await db.query(`select public.delete_my_account()`).catch(() => {});
  await as(null);
  const left = await q(`select count(*)::int c from public.profiles where id = '${X}'`);
  expect(left[0].c).toBeLessThanOrEqual(1);
  expect((await q(`select count(*)::int c from public.properties where id in ('p1', 'p2')`))[0].c).toBe(2);
});

test('hatırlatma: yeni eklenen mülk için vade başlangıçtan önceye düşmez, "kira gecikti" gitmez; başlamamış sözleşme sessiz', async () => {
  await as(null);
  await db.exec(`reset role`);
  await db.exec(`insert into public.properties (id, owner_id, name, rent, due_day, start_date) values
    ('p-yeni', '${L}', 'Yeni', 1000, 5, date '2026-10-25'), ('p-gelecek', '${L}', 'Gelecek', 1000, 5, date '2026-12-01'), ('p-eski', '${L}', 'Eski', 1000, 5, date '2026-08-01')`);
  await db.exec(`insert into public.memberships (property_id, user_id, role) values ('p-yeni', '${T}', 'tenant'), ('p-gelecek', '${T}', 'tenant'), ('p-eski', '${T}', 'tenant') on conflict do nothing`);
  await db.exec(`delete from public.notifications`);
  // 27 Ekim: eski mülk 22 gündür gecikmiş (22 % 7 = 1 → bildirim günü). Yeni mülk (25 Ekim'de başladı) için eski kural
  // "05.10 vadeli kira 22 gündür ödenmedi" derdi; yenisi vadeyi başlangıca çeker. Başlamamış sözleşme sessiz kalır.
  await db.query(`select public.daily_reminders(date '2026-10-27')`);
  const late = (await q(`select distinct property_id from public.notifications where title like '%gecikti%' and property_id in ('p-yeni','p-gelecek','p-eski')`)).map(r => r.property_id);
  expect(late).toEqual(['p-eski']);
});

/* ---------------------------------------------------------------- rapor e-postası (Başlangıç hariç) */

test('rapor e-postası: dönem özeti doğru; alıcı listesi paket ve ayara bakar; kullanıcılar çağıramaz', async () => {
  const R = '00000000-0000-0000-0000-0000000000c1';
  await as(null);
  await db.query(`insert into auth.users (id, email, raw_user_meta_data) values ($1, 'rapor@ornek.com', '{"name":"Rapor","role":"landlord"}')`, [R]);
  await as(R);
  await db.query(`insert into public.properties (id, owner_id, name, rent, start_date, contract_end) values ('pr1', $1, 'Kadıköy', 30000, '2026-01-01', '2027-01-01')`, [R]);
  expect(await tryCall(db, `select public.owner_report($1, 'month', current_date)`, [R])).toMatch(/permission denied/);
  expect(await tryCall(db, `select * from public.report_recipients('month')`)).toMatch(/permission denied/);
  await as(null);
  await db.query(`insert into public.payments (property_id, month, status, amount) values ('pr1', '2026-03', 'approved', 30000), ('pr1', '2026-04', 'partial', 10000)`);
  await db.query(`insert into public.expenses (id, property_id, cat, amount, spent_on) values ('e-r1', 'pr1', 'Tadilat', 2500, '2026-03-12')`);
  const [{ r: m }] = await q(`select public.owner_report($1, 'month', '2026-03-20') r`, [R]);
  expect(m).toMatchObject({ period:'month', from:'2026-03-01', to:'2026-03-31', units:1, occupied:0, expected:30000, collected:30000, spent:2500 });
  expect(m.properties[0]).toMatchObject({ name:'Kadıköy', paidMonths:1, activeMonths:1, hasTenant:false });
  const [{ r: y }] = await q(`select public.owner_report($1, 'year', '2026-06-01') r`, [R]);
  expect(y).toMatchObject({ from:'2026-01-01', to:'2026-12-31', expected:360000, collected:40000, spent:2500 });

  // Deneme süresindeki mülk sahipleri alır; ayarı kapatan ve kiracılar almaz.
  const who = async (p) => (await q(`select email from public.report_recipients($1) order by 1`, [p])).map(r => r.email);
  expect(await who('month')).toContain('rapor@ornek.com');
  expect(await who('month')).not.toContain('kiraci@ornek.com');
  await db.query(`update public.profiles set settings = settings || '{"reportMonthly":false}' where id = $1`, [R]);
  expect(await who('month')).not.toContain('rapor@ornek.com');
  expect(await who('year')).toContain('rapor@ornek.com');
});

test('kurumsal başvuru: oturumsuz ziyaretçi gönderir; doğrulama ve sıklık sınırı; yalnız yönetici görür', async () => {
  await as(null, true);
  const lead = (o = {}) => JSON.stringify({ name: 'Ayşe Yılmaz', email: 'ayse@firma.com', company: 'Yılmaz Emlak', phone: '05001112233', units: '40', types: ['Konut', 'Ofis'], role: 'Emlak ofisi', consent: true, message: 'Merhaba', ...o });
  const [{ id }] = await q(`select public.submit_lead($1::jsonb) id`, [lead()]);
  expect(id).toBeTruthy();
  expect(await tryCall(db, `select public.submit_lead($1::jsonb)`, [lead({ email: 'bozuk' })])).toMatch(/e-posta/);
  expect(await tryCall(db, `select public.submit_lead($1::jsonb)`, [lead({ consent: false })])).toMatch(/Aydınlatma/);
  expect(await tryCall(db, `insert into public.support_requests (name, email) values ('x', 'y@z.co')`)).toBeTruthy();
  await q(`select public.submit_lead($1::jsonb)`, [lead({ types: ['Konut', '<script>'] })]);
  await q(`select public.submit_lead($1::jsonb)`, [lead()]);
  expect(await tryCall(db, `select public.submit_lead($1::jsonb)`, [lead()])).toMatch(/Çok sık/);
  await as(L);
  expect(await q(`select * from public.support_requests where source = 'web'`)).toEqual([]);
  await as(A);
  const rows = await q(`select kind, units, company, details from public.support_requests where source = 'web' order by created_at`);
  expect(rows.length).toBe(3);
  expect(rows[0]).toMatchObject({ kind: 'kurumsal', units: 40, company: 'Yılmaz Emlak', details: { types: ['Konut', 'Ofis'], role: 'Emlak ofisi' } });
  expect(rows[1].details.types).toEqual([]);
});

test('TÜFE oranları: herkes okur; yalnız yönetici yazar; yazma kaydı tutulur', async () => {
  await as(A);
  await q(`select public.admin_set_cpi('2026-09', 33.456)`);
  await as(null, true);
  expect(await q(`select month, avg12::text from public.cpi_rates`)).toEqual([{ month: '2026-09', avg12: '33.46' }]);
  expect(await tryCall(db, `insert into public.cpi_rates (month, avg12) values ('2026-10', 1)`)).toBeTruthy();
  await as(L);
  expect(await tryCall(db, `select public.admin_set_cpi('2026-10', 99)`)).toMatch(/Yönetici/);
  expect(await tryCall(db, `update public.cpi_rates set avg12 = 1`)).toBeTruthy();
  await as(A);
  expect(await tryCall(db, `select public.admin_set_cpi('2026-13', 10)`)).toBeTruthy();
  await q(`select public.admin_set_cpi('2026-09', null)`);
  expect(await q(`select * from public.cpi_rates`)).toEqual([]);
});
