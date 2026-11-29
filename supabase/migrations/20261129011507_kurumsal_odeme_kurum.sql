-- kurumsal ödeme kurum
-- Kurumsal ödeme isteği kuruma bağlanır ve müşteri tarafı eklenir:
--   * corp_payments.org_id / period / due_on / receipt / auto: istek kuruma ve döneme (ayın ilk günü) bağlı; aynı kurum ve dönem için
--     iptal edilmemiş ikinci istek açılamaz (benzersiz dizin).
--   * organizations.pay_code: kurumun kalıcı açıklama kodu (site sakinlerindeki gen_pay_code mantığı); her ay aynı kod kullanılır.
--     organizations.auto_pay: her ayın 1'inde otomatik istek (varsayılan kapalı; yönetici kurum kartından açar).
--   * admin_org_pay_request: yönetici, Kurumlar → "Ödeme iste". İstek master yöneticiye gider (Havale/EFT e-postası + bildirim).
--   * pay_confirm: kurum isteği ödenince paket master'a tanımlanır (grant_plan) ve sözleşme bitişi ödenen dönemin sonuna uzar.
--   * my_corp_payments: müşteri yalnız kendine açılmış, kuruma bağlı bekleyen istekleri görür (bireysel hesaplara hiç dönmez).
--   * corp_pay_receipt: müşteri dekont yükler ("odeme-<kişi>/" klasörü); yöneticiye bildirim.
--   * org_pay_daily (cron): ayın 1'inde otomatik istekler; son ödemeden 3 gün önce ve gecikince müşteriye birer kez hatırlatma.
-- Yalnız ekleme: eski istemciyle uyumlu, yeniden çalıştırılabilir.

alter table public.corp_payments add column if not exists org_id uuid references public.organizations(id) on delete set null;
alter table public.corp_payments add column if not exists period date;
alter table public.corp_payments add column if not exists due_on date;
alter table public.corp_payments add column if not exists receipt jsonb;
alter table public.corp_payments add column if not exists auto boolean not null default false;
create index if not exists corp_payments_org on public.corp_payments (org_id);
create unique index if not exists corp_payments_org_period on public.corp_payments (org_id, period)
  where org_id is not null and period is not null and status <> 'cancelled';

alter table public.organizations add column if not exists pay_code text default public.gen_pay_code();
alter table public.organizations add column if not exists auto_pay boolean not null default false;
-- Eski kurumlara kod: boş olanlara yaz, olası çakışmayı (çok düşük olasılık) yeni kodla çöz.
do $$
begin
  update public.organizations set pay_code = public.gen_pay_code() where pay_code is null;
  loop
    update public.organizations o set pay_code = public.gen_pay_code()
     where o.id in (select id from (select id, row_number() over (partition by pay_code order by created_at) rn from public.organizations) x where rn > 1);
    exit when not found;
  end loop;
end $$;
create unique index if not exists organizations_pay_code_key on public.organizations (pay_code);

/** İç işlev: kurum için ödeme isteği açar (yönetici formu ve aylık otomatik iş kullanır).
    İstek master yöneticiye bağlanır; Havale/EFT'de banka bilgisi saklanır, e-posta kuyruğa girer (açıklama kodu: kurumun kodu);
    master'a bildirim gider (dokununca ödeme kartı açılır). Master ya da banka hesabı yoksa hata. */
create or replace function public.org_pay_make(oid uuid, m text, amt numeric, per date, due date, n int, sec text, acc_id uuid, why text, is_auto boolean)
returns public.corp_payments language plpgsql security definer set search_path = public as $$
declare
  o public.organizations; mu uuid; acc public.pay_accounts; r public.corp_payments; mail text; nm text;
  pe date; til timestamptz;
begin
  select * into o from public.organizations where id = oid;
  if o.id is null then raise exception 'Kurum bulunamadı' using errcode = 'P0002'; end if;
  select user_id into mu from public.org_members where org_id = oid and is_master;
  if mu is null then raise exception 'Kurumun master yöneticisi yok' using errcode = '22023'; end if;
  if m is null or m not in ('havale','pos') then raise exception 'Ödeme yöntemi seç' using errcode = '22023'; end if;
  if amt is null or amt <= 0 then raise exception 'Tutarı yaz' using errcode = '22023'; end if;
  if per is null then raise exception 'Dönemi seç' using errcode = '22023'; end if;
  per := date_trunc('month', per)::date;
  pe := (per + interval '1 month' - interval '1 day')::date;
  til := ((pe + 1)::timestamp at time zone 'Europe/Istanbul');
  n := coalesce(n, o.units, (select count(*)::int from public.properties p where p.org_id = oid), 1);
  if n < 1 then n := 1; end if;
  sec := coalesce(nullif(sec, ''), o.sector);
  if sec not in ('site','avm','gyo','depo','emlak','family','diger') then raise exception 'Sektör gerekli' using errcode = '22023'; end if;
  if exists (select 1 from public.corp_payments c where c.org_id = oid and c.period = per and c.status <> 'cancelled') then
    raise exception 'Bu dönem için zaten ödeme isteği var' using errcode = '23505';
  end if;
  if m = 'havale' then
    select * into acc from public.pay_accounts where id = acc_id;
    if acc.id is null then select * into acc from public.pay_accounts where is_default; end if;
    if acc.id is null then select * into acc from public.pay_accounts order by created_at limit 1; end if;
    if acc.id is null then raise exception 'Önce Ödeme ayarlarından banka hesabı ekle' using errcode = '22023'; end if;
  end if;
  insert into public.corp_payments (user_id, org_id, method, plan, units, sector, until, amount, account, why, created_by, period, due_on, auto)
  values (mu, oid, m, 'kurumsal', n, sec, til, round(amt, 2),
          case when m = 'havale' then jsonb_build_object('bank', acc.bank, 'holder', acc.holder, 'iban', acc.iban, 'note', acc.note) end,
          coalesce(nullif(btrim(why), ''), o.name || ' · ' || to_char(per, 'YYYY-MM')), auth.uid(), per, due, coalesce(is_auto, false))
  returning * into r;
  select lower(email) into mail from auth.users where id = mu;
  select name into nm from public.profiles where id = mu;
  if m = 'havale' and mail is not null then
    insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
    values ('havale_bilgi', mail, 'tr', jsonb_build_object('name', nm, 'plan', 'kurumsal', 'units', n, 'amount', r.amount, 'ref', o.pay_code,
            'until', til, 'bank', acc.bank, 'holder', acc.holder, 'iban', acc.iban, 'note', acc.note), 'havale-' || r.ref)
    on conflict do nothing;
  end if;
  -- Bildirim (corp-req-…): Havale/EFT e-postası ayrıca gittiği için push fonksiyonu bunun için bildirim e-postası üretmez.
  insert into public.notifications (user_id, title, body, url, tag)
  values (mu, 'Ödeme isteğiniz var: ' || public.fmt_tl(r.amount),
          case when m = 'havale' then 'Havale bilgileri için dokunun.' else 'Kartla ödemek için dokunun.' end,
          '/uygulama?odeme=' || r.id, 'corp-req-' || r.id)
  on conflict do nothing;
  perform public.audit('pay.request', mu::text, jsonb_build_object('ref', r.ref, 'org', oid, 'method', m, 'period', per, 'amount', r.amount, 'auto', coalesce(is_auto, false)));
  return r;
end $$;
revoke execute on function public.org_pay_make(uuid, text, numeric, date, date, int, text, uuid, text, boolean) from public, anon, authenticated;

/** Yönetici: Kurumlar → "Ödeme iste". p: {method, amount, period: 'YYYY-MM', due_on?: 'YYYY-MM-DD', units?, sector?, account_id?, why?}.
    Döner: {id, ref, code, email, phone, name, account}. */
create or replace function public.admin_org_pay_request(oid uuid, p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.corp_payments; per date; due date; mail text; ph text; nm text; code text;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if coalesce(p ->> 'period', '') !~ '^\d{4}-\d{2}$' then raise exception 'Dönemi YYYY-AA biçiminde yaz' using errcode = '22023'; end if;
  per := (p ->> 'period' || '-01')::date;
  if coalesce(p ->> 'due_on', '') <> '' then
    if p ->> 'due_on' !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Son ödeme tarihini YYYY-AA-GG biçiminde yaz' using errcode = '22023'; end if;
    due := (p ->> 'due_on')::date;
  end if;
  r := public.org_pay_make(oid, p ->> 'method', nullif(p ->> 'amount', '')::numeric, per, due, nullif(p ->> 'units', '')::int,
                           p ->> 'sector', nullif(p ->> 'account_id', '')::uuid, p ->> 'why', false);
  select lower(email) into mail from auth.users where id = r.user_id;
  select phone, name into ph, nm from public.profiles where id = r.user_id;
  select pay_code into code from public.organizations where id = oid;
  return jsonb_build_object('id', r.id, 'ref', r.ref, 'code', code, 'email', mail, 'phone', coalesce(ph, ''), 'name', coalesce(nm, ''), 'account', r.account);
end $$;
revoke execute on function public.admin_org_pay_request(uuid, jsonb) from public, anon;
grant execute on function public.admin_org_pay_request(uuid, jsonb) to authenticated;

/** Yönetici: kurumun aylık otomatik ödeme isteğini açar/kapatır. */
create or replace function public.admin_org_auto_pay(oid uuid, on_ boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  update public.organizations set auto_pay = coalesce(on_, false), updated_at = now() where id = oid;
  if not found then raise exception 'Kurum bulunamadı' using errcode = 'P0002'; end if;
  perform public.audit('org.auto_pay', oid::text, jsonb_build_object('on', coalesce(on_, false)));
end $$;
revoke execute on function public.admin_org_auto_pay(uuid, boolean) from public, anon;
grant execute on function public.admin_org_auto_pay(uuid, boolean) to authenticated;

/** İç işlev: ödeme alındı. Bekleyen isteği ödendi yapar ve paketi tanımlar (aynı istek ikinci kez işlenmez).
    Kurum isteğinde sözleşme bitişi ödenen dönemin sonuna uzar (daha ileriyse değişmez). */
create or replace function public.pay_confirm(pref text, provider_ref text default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare r public.corp_payments; pe date;
begin
  select * into r from public.corp_payments where ref = pref for update;
  if r.id is null or r.status <> 'pending' then return false; end if;
  update public.corp_payments set status = 'paid', paid_at = now(), provider_ref = coalesce(pay_confirm.provider_ref, corp_payments.provider_ref) where id = r.id;
  perform public.grant_plan(r.user_id, r.plan, r.until, 'Ödeme ' || r.ref || ' (' || r.method || ')', r.units, r.sector);
  if r.org_id is not null then
    pe := case when r.period is not null then (r.period + interval '1 month' - interval '1 day')::date
               else (r.until at time zone 'Europe/Istanbul')::date end;
    if pe is not null then
      update public.organizations set contract_until = greatest(coalesce(contract_until, pe), pe), updated_at = now() where id = r.org_id;
    end if;
  end if;
  return true;
end $$;
revoke execute on function public.pay_confirm(text, text) from public, anon, authenticated;

/** Müşteri: kendisine açılmış, kuruma bağlı bekleyen ödeme istekleri (ana ekrandaki "Ödeme bekliyor" kartı).
    Bireysel paket istekleri (org_id boş) hiç dönmez: kart yalnız kurum yöneticisine görünür. */
create or replace function public.my_corp_payments()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', c.id, 'org', o.name, 'amount', c.amount, 'method', c.method, 'period', c.period, 'due_on', c.due_on,
      'code', o.pay_code, 'bank', c.account ->> 'bank', 'holder', c.account ->> 'holder', 'iban', c.account ->> 'iban',
      'pay_url', c.pay_url, 'receipt', c.receipt is not null, 'receipt_name', c.receipt ->> 'name', 'created_at', c.created_at)
    order by c.created_at), '[]'::jsonb)
  from public.corp_payments c join public.organizations o on o.id = c.org_id
  where c.user_id = auth.uid() and c.status = 'pending' and c.org_id is not null
$$;
revoke execute on function public.my_corp_payments() from public, anon;
grant execute on function public.my_corp_payments() to authenticated;

/** Müşteri: bekleyen isteğe dekont ekler. Dosya önce "odeme-<kişi>/" klasörüne yüklenir; yöneticilere bildirim gider. */
create or replace function public.corp_pay_receipt(pid uuid, path text, name text)
returns void language plpgsql security definer set search_path = public as $$
declare r public.corp_payments;
begin
  select * into r from public.corp_payments where id = pid and user_id = auth.uid() and org_id is not null;
  if r.id is null then raise exception 'Ödeme bulunamadı' using errcode = 'P0002'; end if;
  if r.status <> 'pending' then raise exception 'Bu ödeme zaten sonuçlandı' using errcode = '22023'; end if;
  if coalesce(path, '') not like 'odeme-' || auth.uid()::text || '/%' then raise exception 'Geçersiz dosya' using errcode = '22023'; end if;
  update public.corp_payments set receipt = jsonb_build_object('path', path, 'name', left(coalesce(nullif(btrim(name), ''), 'Dekont'), 120), 'at', now())
   where id = pid;
  insert into public.notifications (user_id, title, body, url, tag)
  select a.user_id, 'Dekont yüklendi: ' || r.ref, public.fmt_tl(r.amount) || ' · Kurumsal ödeme → Ödeme istekleri', '/admin', 'corp-rcpt-' || r.id || '-' || a.user_id
  from public.admins a
  on conflict do nothing;
end $$;
revoke execute on function public.corp_pay_receipt(uuid, text, text) from public, anon;
grant execute on function public.corp_pay_receipt(uuid, text, text) to authenticated;

-- Dekont dosyası: "odeme-<kişi>/<dosya>" klasörüne yalnız kişinin kendisi yükler; okuma evim_read kuralıyla (yükleyen ve yönetici).
drop policy if exists corp_receipt_write on storage.objects;
create policy corp_receipt_write on storage.objects for insert to authenticated
  with check (bucket_id = 'evim' and (storage.foldername(name))[1] = 'odeme-' || (select auth.uid())::text);

/** Günlük iş (cron): ayın 1'inde aylık otomatik istekler; ardından müşteriye hatırlatmalar.
    Otomatik istek: auto_pay açık, etkin, sözleşmesi bitmemiş, sözleşme bedeli girilmiş ve master yöneticisi olan kurum;
    tutar sözleşme bedeli, yöntem Havale/EFT, son ödeme ayın 10'u. Aynı kurum ve dönem için ikinci istek açılmaz.
    Hatırlatma: son ödemeden 3 gün önce ve son ödeme günü geçince birer kez (bildirim; push fonksiyonu bildirim e-postasını da gönderir).
    Döner: {created, reminded}. */
create or replace function public.org_pay_daily(d date default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  today date := coalesce(d, (now() at time zone 'Europe/Istanbul')::date);
  per date := date_trunc('month', today)::date;
  k record; made int := 0; before int; rem int;
begin
  if extract(day from today) = 1 then
    for k in
      select x.id, (x.billing ->> 'monthly_fee')::numeric as fee from public.organizations x
       where x.auto_pay and x.status = 'active' and (x.contract_until is null or x.contract_until >= today)
         and coalesce(x.billing ->> 'monthly_fee', '') ~ '^[0-9]+(\.[0-9]+)?$' and (x.billing ->> 'monthly_fee')::numeric > 0
         and exists (select 1 from public.org_members m where m.org_id = x.id and m.is_master)
         and not exists (select 1 from public.corp_payments c where c.org_id = x.id and c.period = per and c.status <> 'cancelled')
    loop
      begin
        perform public.org_pay_make(k.id, 'havale', k.fee, per, per + 9, null, null, null, null, true);
        made := made + 1;
      exception when others then
        -- Bir kurumun hatası (ör. banka hesabı yok) diğerlerini durdurmaz.
        raise warning 'org_pay_daily %: %', k.id, sqlerrm;
      end;
    end loop;
  end if;
  select count(*) into before from public.notifications;
  insert into public.notifications (user_id, title, body, url, tag)
  select c.user_id, 'Ödeme hatırlatması: ' || public.fmt_tl(c.amount),
         o.name || ' · son ödeme ' || to_char(c.due_on, 'DD.MM.YYYY') || '. Havale bilgileri için dokunun.',
         '/uygulama?odeme=' || c.id, 'corp-rem3-' || c.id
  from public.corp_payments c join public.organizations o on o.id = c.org_id
  where c.status = 'pending' and c.due_on is not null and today >= c.due_on - 3 and today <= c.due_on
  on conflict do nothing;
  insert into public.notifications (user_id, title, body, url, tag)
  select c.user_id, 'Ödemeniz gecikti: ' || public.fmt_tl(c.amount),
         o.name || ' · son ödeme ' || to_char(c.due_on, 'DD.MM.YYYY') || ' idi. Havale bilgileri için dokunun.',
         '/uygulama?odeme=' || c.id, 'corp-late-' || c.id
  from public.corp_payments c join public.organizations o on o.id = c.org_id
  where c.status = 'pending' and c.due_on is not null and today > c.due_on
  on conflict do nothing;
  rem := (select count(*) from public.notifications) - before;
  return jsonb_build_object('created', made, 'reminded', rem);
end $$;
revoke execute on function public.org_pay_daily(date) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-org-pay';
    perform cron.schedule('anahtar-org-pay', '0 6 * * *', 'select public.org_pay_daily()');
  end if;
end $$;

/** Kurumlar listesi: son ödeme isteği de döner (Hesaplar → Kurum kutusu ve kurum kartı). */
create or replace function public.admin_orgs()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(to_jsonb(o) || jsonb_build_object(
      'members', (select count(*) from public.org_members m where m.org_id = o.id),
      'unit_count', (select count(*) from public.properties p where p.org_id = o.id),
      'master', (select jsonb_build_object('id', m.user_id, 'name', p.name, 'email', u.email)
                 from public.org_members m join public.profiles p on p.id = m.user_id left join auth.users u on u.id = m.user_id
                 where m.org_id = o.id and m.is_master),
      'master_invite', (select i.code from public.org_invites i where i.org_id = o.id and i.master and i.accepted_by is null
                        and i.expires_at > now() order by i.created_at desc limit 1),
      'last_pay', (select jsonb_build_object('id', c.id, 'ref', c.ref, 'status', c.status, 'amount', c.amount, 'period', c.period,
                          'due_on', c.due_on, 'created_at', c.created_at, 'paid_at', c.paid_at, 'receipt', c.receipt is not null)
                   from public.corp_payments c where c.org_id = o.id and c.status <> 'cancelled' order by c.created_at desc limit 1))
    order by o.created_at desc) from public.organizations o), '[]'::jsonb);
end $$;
grant execute on function public.admin_orgs() to authenticated;

/** Hesapların rolleri: kurum rolünde kurum kimliği, master bilgisi ve rol adı da döner (Hesaplar'daki etiketler). */
create or replace function public.admin_user_roles()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return coalesce((
    with r as (
      select a.user_id as uid, 'admin' as k, null::text as org, null::text as sector, null::uuid as org_id, false as master, null::text as role from public.admins a
      union select p.id, 'landlord', null, null, null, false, null from public.profiles p
        where p.role = 'landlord' or exists (select 1 from public.properties x where x.owner_id = p.id)
      union select m.user_id, 'tenant', null, null, null, false, null from public.memberships m where m.role = 'tenant'
      union select s.user_id, case when s.role = 'malik' then 'site_malik' else 'site_kiraci' end, o.name, o.sector, null, false, null
        from public.site_residents s join public.organizations o on o.id = s.org_id where s.user_id is not null
      union select om.user_id, 'org', o.name, o.sector, o.id, om.is_master, rl.name
        from public.org_members om join public.organizations o on o.id = om.org_id left join public.org_roles rl on rl.id = om.role_id
      union select t.member_id, 'team', null, null, null, false, null from public.team_members t
      union select p.id, 'team', null, null, null, false, null from public.profiles p where p.role = 'team'
    )
    select jsonb_object_agg(uid, roles) from (
      select uid, jsonb_agg(jsonb_build_object('k', k, 'org', org, 'sector', sector, 'org_id', org_id, 'master', master, 'role', role) order by k, org) as roles
      from r group by uid
    ) g), '{}'::jsonb);
end $$;
revoke execute on function public.admin_user_roles() from public, anon;
grant execute on function public.admin_user_roles() to authenticated;
