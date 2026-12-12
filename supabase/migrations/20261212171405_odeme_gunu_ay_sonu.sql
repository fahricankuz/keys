-- Ödeme günü 1–31, "31" = ayın son günü; AVM, depo ve GYO'da kurum geneli kira ve ortak gider günü.
--
-- 1. Ödeme günü artık 29, 30 ve 31 olabilir. O ayda o gün yoksa vade ayın son günüdür (30 → Şubat'ta 28/29; 31 → her ayın son günü).
--    Hesap tek yerde: public.due_in(ay, gün). Mülk sahibi hatırlatmaları, kira belgesi, kira karnesi, yönetim göstergeleri ve otomatik
--    tahakkuk bunu kullanır (önceden 29+ gün ya hata verirdi ya ertesi aya taşardı; bu yüzden sınır 28'di).
-- 2. site_auto.rent_due_day: AVM, depo ve GYO'da kurumun kira ödeme günü. Birimin sözleşmesinde gün yoksa bu gün kullanılır.
--    Ticari kurumda site_auto.due_day ortak gider (aidat) günüdür; yalnız rent_due_day girilmişse (yeni panelden kaydedilmişse) kullanılır,
--    böylece bugün açık olan kurumlarda ortak gider vadesi değişmez (eskiden olduğu gibi kira günüyle aynı kalır).
-- 3. site_units.aidat_due_day: birimin kendi ortak gider günü (boşsa kurumun günü, o da yoksa kira günü).
-- Yalnız sütun ekler, sınır kuralını genişletir ve işlevleri yeniler: eski kodla uyumlu, yeniden çalıştırılabilir.

/** Ayın (YYYY-AA) ödeme günü: gün o ayda yoksa ayın son günü; boş ya da 1'den küçükse ayın 1'i. */
create or replace function public.due_in(month text, day int)
returns date language sql stable set search_path = public as $$
  select (to_date(month, 'YYYY-MM')
          + (least(greatest(coalesce(day, 1), 1),
                   extract(day from (to_date(month, 'YYYY-MM') + interval '1 month' - interval '1 day'))::int) - 1))::date
$$;

alter table public.properties drop constraint if exists properties_due_day_check;
alter table public.properties add constraint properties_due_day_check check (due_day between 1 and 31);
alter table public.site_units drop constraint if exists site_units_due_day_check;
alter table public.site_units add constraint site_units_due_day_check check (due_day is null or due_day between 1 and 31);
alter table public.site_auto drop constraint if exists site_auto_due_day_check;
alter table public.site_auto add constraint site_auto_due_day_check check (due_day between 1 and 31);

alter table public.site_auto add column if not exists rent_due_day int;
alter table public.site_auto drop constraint if exists site_auto_rent_due_day_check;
alter table public.site_auto add constraint site_auto_rent_due_day_check check (rent_due_day is null or rent_due_day between 1 and 31);
alter table public.site_units add column if not exists aidat_due_day int;
alter table public.site_units drop constraint if exists site_units_aidat_due_day_check;
alter table public.site_units add constraint site_units_aidat_due_day_check check (aidat_due_day is null or aidat_due_day between 1 and 31);

/** Otomatik tahakkuk: sitede o ayın aidatı (aidatı tanımlı her daire); AVM, depo ve GYO'da kiracısı olan ve sözleşmesi süren
    birimlerin kirası ve ortak gideri. Vade: kira için birimin günü, yoksa kurumun kira günü; ortak gider için birimin ortak gider günü,
    yoksa kurumun ortak gider günü, yoksa kira günü. Aynı ay için ikinci çalıştırma bir şey eklemez. */
create or replace function public.site_auto_run(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare a record; m text := to_char(today, 'YYYY-MM'); m0 date := date_trunc('month', today)::date;
        m1 date := (date_trunc('month', today) + interval '1 month' - interval '1 day')::date; n int := 0; k int; missing boolean;
begin
  for a in select s.*, o.sector, o.modules from public.site_auto s join public.organizations o on o.id = s.org_id and o.status = 'active'
           where s.enabled and o.sector in ('site','avm','depo','gyo') and extract(day from today) >= s.run_day
             and coalesce(s.last_month, '') < m and m >= coalesce(s.start_month, m) loop
    missing := false;
    if a.sector = 'site' then
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on)
      select a.org_id, u.id, m, 'aidat', '', u.aidat,
             public.due_in(case when a.due_day < a.run_day then to_char(m0 + interval '1 month', 'YYYY-MM') else m end, a.due_day)
      from public.site_units u where u.org_id = a.org_id and u.aidat > 0
      on conflict (unit_id, month, kind, title) do nothing;
      get diagnostics k = row_count;
      n := n + k;
    else
      -- Kiracısı olan ve sözleşmesi bu ay süren birimler.
      create temporary table if not exists _auto_units (id uuid, rent numeric, currency text, rate numeric, mult numeric, aidat numeric, due date) on commit drop;
      alter table _auto_units add column if not exists aidat_due date;
      truncate _auto_units;
      insert into _auto_units (id, rent, currency, rate, mult, aidat, due, aidat_due)
      select u.id, u.rent, u.currency, public.fx_rate(u.currency, today),
             case when u.vat then 1.2 when u.stopaj then 0.8 else 1 end, u.aidat,
             case when coalesce(u.due_day, a.rent_due_day) is not null then public.due_in(m, coalesce(u.due_day, a.rent_due_day)) end,
             case when coalesce(u.aidat_due_day, case when a.rent_due_day is not null then a.due_day end) is not null
                  then public.due_in(m, coalesce(u.aidat_due_day, case when a.rent_due_day is not null then a.due_day end)) end
      from public.site_units u
      where u.org_id = a.org_id
        and (u.lease_start is null or u.lease_start <= m1) and (u.lease_end is null or u.lease_end >= m0)
        and (exists (select 1 from public.site_residents r where r.unit_id = u.id and r.role = 'kiraci')
             or exists (select 1 from public.properties p join public.memberships mb on mb.property_id = p.id and mb.role = 'tenant' where p.site_unit_id = u.id));
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, currency, fx, orig_amount, due_on)
      select a.org_id, x.id, m, 'kira', '', round(x.rent * x.rate * x.mult, 2), x.currency,
             case when x.currency <> 'TRY' then x.rate end, case when x.currency <> 'TRY' then x.rent end, x.due
      from _auto_units x where x.rent > 0 and x.rate is not null
      on conflict (unit_id, month, kind, title) do nothing;
      get diagnostics k = row_count;
      n := n + k;
      if 'ortak_gider' = any(a.modules) then
        insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on)
        select a.org_id, x.id, m, 'ortak_gider', '', x.aidat, coalesce(x.aidat_due, x.due) from _auto_units x where x.aidat > 0
        on conflict (unit_id, month, kind, title) do nothing;
        get diagnostics k = row_count;
        n := n + k;
      end if;
      missing := exists (select 1 from _auto_units x where x.rent > 0 and x.rate is null);
    end if;
    -- Kuru henüz olmayan dövizli birim varsa ay kapanmaz; iş ertesi gün yalnız eksikleri yazar.
    if not missing then update public.site_auto set last_month = m where org_id = a.org_id; end if;
  end loop;
  return n;
end $$;
revoke execute on function public.site_auto_run(date) from public, anon, authenticated;

-- Aşağıdaki işlevler önceki tanımlarının aynısıdır; vade hesabı public.due_in'e geçti. daily_reminders'ta ayrıca gecikme, bu ayın
-- vadesi henüz gelmediyse geçen ayın kirasına bakar: ayın son günü vadeli kiranın gecikmesi ancak ertesi ay görülür (önceden 28 vadeli
-- kiranın Şubat gecikmesi de bu yüzden hiç bildirilmiyordu). Geciken kira, bir sonraki vadeye kadar haftada bir hatırlatılır.

create or replace function public.daily_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare
  p      public.properties;
  mb     public.memberships;
  s      jsonb;
  mkey   text := to_char(today, 'YYYY-MM');
  due    date;
  paid   text;
  soon   date;   -- yaklaşan vade: bu ayın vadesi geçtiyse gelecek ayınki (ayın 1'i vadeli kira için ay sonunda hatırlatma)
  spaid  text;
  lkey   text;   -- gecikmesi bakılan ay: bu ayın vadesi henüz gelmediyse geçen ay (ay sonu vadeli kiranın gecikmesi ertesi ay görünür)
  ldue   date;
  lpaid  text;
  n      int := 0;
  before int;
begin
  select count(*) into before from public.notifications;

  for p in select * from public.properties loop
    continue when p.start_date > today;                      -- sözleşme henüz başlamadı
    due := public.due_in(to_char(today, 'YYYY-MM'), p.due_day);
    -- İlk ayda vade, sözleşme başlangıcından önceye düşmez (yeni eklenen mülk için "kira gecikti" gitmez).
    if to_char(p.start_date, 'YYYY-MM') = mkey and p.start_date > due then due := p.start_date; end if;
    select status into paid from public.payments where property_id = p.id and month = mkey and kind = 'kira';
    if today > due then lkey := mkey; ldue := due; lpaid := paid;
    else
      lkey := to_char(today - interval '1 month', 'YYYY-MM');
      ldue := public.due_in(lkey, p.due_day);
      if to_char(p.start_date, 'YYYY-MM') = lkey and p.start_date > ldue then ldue := p.start_date; end if;
      if to_char(p.start_date, 'YYYY-MM') > lkey then ldue := null; end if;   -- geçen ay sözleşme yoktu
      select status into lpaid from public.payments where property_id = p.id and month = lkey and kind = 'kira';
    end if;
    soon := case when due >= today then due
                 else public.due_in(to_char(today + interval '1 month', 'YYYY-MM'), p.due_day) end;
    select status into spaid from public.payments where property_id = p.id and month = to_char(soon, 'YYYY-MM') and kind = 'kira';

    for mb in select * from public.memberships where property_id = p.id loop
      select settings into s from public.profiles where id = mb.user_id;

      -- Ayarlardan kapatılan hatırlatma türleri atlanır (varsayılan açık).
      -- Kira günü yaklaşıyor: kiracıya ve mülk sahibine (ödeme henüz yoksa).
      if spaid is null and coalesce((s ->> 'remindRent')::boolean, true)
         and soon - today = coalesce((s ->> 'rentDays')::int, 3) and soon <= p.contract_end then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id,
                case when mb.role = 'tenant' then 'Kira günü yaklaşıyor' else p.name || ': kira günü yaklaşıyor' end,
                case when mb.role = 'tenant'
                     then p.name || ': ' || public.fmt_tl(p.rent) || ', son gün ' || to_char(soon, 'DD.MM.YYYY') || '.'
                     else public.fmt_tl(p.rent) || ' kira ' || to_char(soon, 'DD.MM.YYYY') || ' tarihinde ödenecek; henüz dekont yok.' end,
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'rent-soon-' || p.id)
        on conflict do nothing;
      end if;

      -- Kira günü (kiracı; ödeme henüz yoksa)
      if mb.role = 'tenant' and paid is null and due = today and coalesce((s ->> 'remindRent')::boolean, true) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, 'Bugün kira günü', p.name || ': ' || public.fmt_tl(p.rent) || '. Ödeyince dekontu yükle.',
                '#/kiraci/odemeler', 'rent-due-' || p.id)
        on conflict do nothing;
      end if;

      -- Kira gecikti: vadeden sonraki gün ve ardından haftada bir, iki tarafa
      if ldue is not null and (lpaid is null or lpaid = 'rejected') and today > ldue and (today - ldue) % 7 = 1
         and coalesce((s ->> 'lateNotice')::boolean, true) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id,
                case when mb.role = 'tenant' then 'Kira gecikti' else p.name || ': kira gecikti' end,
                to_char(ldue, 'DD.MM.YYYY') || ' vadeli kira ' || (today - ldue) || ' gündür ödenmedi.',
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'rent-late-' || p.id)
        on conflict do nothing;
      end if;

      -- Sözleşme yenileme
      if coalesce((s ->> 'remindRenew')::boolean, true)
         and p.contract_end - today in (coalesce((s ->> 'renewDays')::int, 60), 30, 7) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, p.name || ': sözleşme yenileme',
                'Sözleşme ' || to_char(p.contract_end, 'DD.MM.YYYY') || ' tarihinde yenileniyor (' || (p.contract_end - today) || ' gün).',
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'renew-' || p.id)
        on conflict do nothing;
      end if;

      -- DASK (ev sahibi)
      if mb.role = 'landlord' and p.dask is not null and coalesce((s ->> 'remindIns')::boolean, true)
         and p.dask - today in (coalesce((s ->> 'insDays')::int, 30), 7) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, p.name || ': DASK yenileme',
                'Poliçe ' || to_char(p.dask, 'DD.MM.YYYY') || ' tarihinde bitiyor.',
                '#/mulk-sahibi/mulk/' || p.id || '/belge', 'dask-' || p.id)
        on conflict do nothing;
      end if;
    end loop;
  end loop;

  -- Tahliye taahhütnamesi tarihleri
  insert into public.notifications (user_id, property_id, title, body, url, tag)
  select m.user_id, d.property_id, 'Tahliye tarihi yaklaşıyor',
         'Taahhütnamedeki tarih: ' || to_char(d.until, 'DD.MM.YYYY'),
         case when m.role = 'tenant' then '#/kiraci/belgeler' else '#/mulk-sahibi/mulk/' || d.property_id || '/belge' end,
         'evict-' || d.id
  from public.documents d
  join public.memberships m on m.property_id = d.property_id
  left join public.profiles pr on pr.id = m.user_id
  where d.cat = 'Tahliye taahhütnamesi' and d.until is not null
    and coalesce((pr.settings ->> 'remindEvict')::boolean, true)
    and d.until - today in (coalesce((pr.settings ->> 'evictDays')::int, 90), 30, 7)
  on conflict do nothing;

  select count(*) - before into n from public.notifications;
  return n;
end $$;
revoke execute on function public.daily_reminders(date) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_kpis(days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  d int := least(greatest(days, 1), 365);
  res jsonb;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  with owners as (
    -- Mağaza test (sandbox) satın alımları erişim verir (access_state) ama ödeyen/gelir sayımına girmez: o hesaplar "abone değil" sayılır.
    select p.id,
           case when exists (select 1 from public.subscriptions sx where sx.user_id = p.id and sx.environment = 'sandbox')
                then public.access_state(p.id) || jsonb_build_object('subscribed', false, 'plan', null)
                else public.access_state(p.id) end a,
           exists (select 1 from public.activity x where x.actor = p.id and x.at > now() - interval '30 days') active
    from public.profiles p where p.role = 'landlord'
  )
  select jsonb_build_object(
    'days', d,
    'users', (select jsonb_build_object('total', count(*), 'landlords', count(*) filter (where role = 'landlord'),
                                        'tenants', count(*) filter (where role = 'tenant'), 'team', count(*) filter (where role = 'team'))
              from public.profiles),
    'signups', jsonb_build_object(
       'period', (select count(*) from public.profiles where created_at > now() - make_interval(0, 0, 0, d)),
       'prev', (select count(*) from public.profiles where created_at <= now() - make_interval(0, 0, 0, d)
                                                       and created_at > now() - make_interval(0, 0, 0, 2 * d))),
    'owners', (select jsonb_build_object('total', count(*),
                 'paying', count(*) filter (where (a ->> 'subscribed')::boolean),
                 'trial', count(*) filter (where (a ->> 'inTrial')::boolean),
                 'expiring', count(*) filter (where (a ->> 'inTrial')::boolean and (a ->> 'trialEnds')::timestamptz < now() + interval '7 days'),
                 'active', count(*) filter (where active),
                 'lapsed', count(*) filter (where not (a ->> 'access')::boolean)) from owners),
    'plans', (select coalesce(jsonb_object_agg(plan, n), '{}'::jsonb) from
               (select a ->> 'plan' plan, count(*) n from owners where (a ->> 'subscribed')::boolean group by 1) x),
    'billingIssues', (select count(*) from public.subscriptions where billing_issue and coalesce(environment, '') <> 'sandbox'),
    'cancelling', (select count(*) from public.subscriptions where active and not will_renew and store <> 'admin' and coalesce(environment, '') <> 'sandbox'),
    'units', jsonb_build_object('total', (select count(*) from public.properties),
                                'connected', (select count(distinct property_id) from public.memberships where role = 'tenant')),
    'rent', jsonb_build_object(
       'month', (select coalesce(sum(amount), 0) from public.payments where kind = 'kira' and status in ('approved','partial') and month = to_char(now(), 'YYYY-MM')),
       'prevMonth', (select coalesce(sum(amount), 0) from public.payments where kind = 'kira' and status in ('approved','partial') and month = to_char(now() - interval '1 month', 'YYYY-MM'))),
    'supportOpen', (select count(*) from public.support_requests where status = 'open'),
    -- Aktivasyon hunisi: mülk sahibi → mülk ekledi → kiracı bağlandı → onaylı ödeme aldı.
    'funnel', (select jsonb_build_object(
       'owners', count(*),
       'withProperty', count(*) filter (where exists (select 1 from public.properties pr where pr.owner_id = o.id)),
       'withTenant', count(*) filter (where exists (select 1 from public.properties pr join public.memberships m on m.property_id = pr.id
                                                     where pr.owner_id = o.id and m.role = 'tenant')),
       'withPayment', count(*) filter (where exists (select 1 from public.properties pr join public.payments pa on pa.property_id = pr.id
                                                      where pr.owner_id = o.id and pa.status in ('approved','partial'))))
       from public.profiles o where o.role = 'landlord'),
    -- Etkin kullanıcı: son 7 / 30 günde en az bir işlem yapan (mülk sahibi, kiracı, ekip).
    'activeUsers', jsonb_build_object(
       'week', (select count(distinct actor) from public.activity where at > now() - interval '7 days'),
       'month', (select count(distinct actor) from public.activity where at > now() - interval '30 days')),
    -- Kiracı davetleri: dönemde oluşturulan ve kabul edilen.
    'invites', jsonb_build_object(
       'created', (select count(*) from public.invites where role = 'tenant' and created_at > now() - make_interval(0, 0, 0, d)),
       'accepted', (select count(*) from public.invites where role = 'tenant' and accepted_at > now() - make_interval(0, 0, 0, d))),
    -- Arıza / tadilat talepleri.
    'requests', jsonb_build_object(
       'open', (select count(*) from public.requests where status < 3),
       'done', (select count(*) from public.requests where status = 3),
       'period', (select count(*) from public.requests where req_date > current_date - d)),
    -- Geçen ayın ödemeleri: vadesinde (ödeme günü ≤ vade günü) ya da geç.
    'punctuality', (select jsonb_build_object(
       'onTime', count(*) filter (where pa.paid_on <= public.due_in(pa.month, pr.due_day)),
       'late', count(*) filter (where pa.paid_on > public.due_in(pa.month, pr.due_day)))
       from public.payments pa join public.properties pr on pr.id = pa.property_id
       where pa.kind = 'kira' and pa.status in ('approved','partial') and pa.paid_on is not null and pa.month = to_char(now() - interval '1 month', 'YYYY-MM')),
    'series', (select coalesce(jsonb_agg(jsonb_build_object('d', g::date,
                 'landlords', (select count(*) from public.profiles where role = 'landlord' and created_at::date = g::date),
                 'tenants', (select count(*) from public.profiles where role <> 'landlord' and created_at::date = g::date)) order by g), '[]'::jsonb)
               from generate_series(current_date - (d - 1), current_date, interval '1 day') g),
    -- Kurum kiraları (AVM, depo, GYO, site): tahsil edilen kira ve ciro farkı (tahakkukta TL'ye çevrilmiş tutar).
    'orgRent', jsonb_build_object(
       'month', (select public.admin_collected(array['kira','ciro'], to_char(now(), 'YYYY-MM'))),
       'prevMonth', (select public.admin_collected(array['kira','ciro'], to_char(now() - interval '1 month', 'YYYY-MM')))),
    -- Aidat hacmi: bireysel mülklerin onaylı aidat ödemeleri + sitelerde tahsil edilen aidat (yakıt, demirbaş, özel toplama dahil).
    'aidat', jsonb_build_object(
       'month', (select coalesce(sum(amount), 0) from public.payments where kind = 'aidat' and status in ('approved','partial') and month = to_char(now(), 'YYYY-MM')),
       'prevMonth', (select coalesce(sum(amount), 0) from public.payments where kind = 'aidat' and status in ('approved','partial') and month = to_char(now() - interval '1 month', 'YYYY-MM')),
       'siteMonth', (select public.admin_collected(array['aidat','yakit','demirbas','ozel'], to_char(now(), 'YYYY-MM'))),
       'sitePrev', (select public.admin_collected(array['aidat','yakit','demirbas','ozel'], to_char(now() - interval '1 month', 'YYYY-MM')))),
    -- Tahmini gelirin tabanı: ödeyen mülk sahipleri paket, dönem (aylık / yıllık) ve mülk adedine göre (fiyat uygulamada).
    'revenueBase', (select coalesce(jsonb_agg(x), '[]'::jsonb) from (
       -- Adet: yöneticinin verdiği pakette subscriptions.units, mağaza ürününde kimlikteki sayı ("bes_5_yillik"), yoksa 1.
       select o.a ->> 'plan' as plan, coalesce(sb.product_id, '') ~* '(yillik|yearly|annual)' as yearly, count(*) as owners,
              sum(greatest(coalesce(sb.units, (regexp_match(coalesce(sb.product_id, ''), '_([0-9]+)_(aylik|yillik)'))[1]::int, 1), 1)) as units
       from owners o left join public.subscriptions sb on sb.user_id = o.id
       where (o.a ->> 'subscribed')::boolean group by 1, 2) x),
    -- Kurumlar: sayı, sektör dağılımı, yönetilen birim (site dairesi, mağaza, depo) ve sözleşmedeki adet.
    'orgs', (select jsonb_build_object(
       'total', count(*), 'active', count(*) filter (where status = 'active'),
       'bySector', (select coalesce(jsonb_object_agg(sector, n), '{}'::jsonb) from (select sector, count(*) n from public.organizations group by 1) s),
       'units', (select count(*) from public.site_units),
       'contracted', coalesce(sum(units), 0),
       'ending', count(*) filter (where contract_until is not null and contract_until < current_date + 60)) from public.organizations)
  ) into res;
  return res;
end $function$;

create or replace function public.create_rent_certificate(pid text, from_month text, to_month text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare p public.properties; me public.profiles; landlord text; rows jsonb; c text; d jsonb; n int; ontime int; total numeric; since text;
begin
  if auth.uid() is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.member_role(pid) is distinct from 'tenant' then raise exception 'Yalnız mülkün kiracısı belge alabilir' using errcode = '42501'; end if;
  if from_month !~ '^\d{4}-\d{2}$' or to_month !~ '^\d{4}-\d{2}$' or from_month > to_month then
    raise exception 'Dönem geçersiz' using errcode = '22023';
  end if;
  since := to_char(public.tenancy_since(pid), 'YYYY-MM');
  if from_month < since then from_month := since; end if;
  if from_month > to_month then raise exception 'Dönem kiracılığından önce' using errcode = '22023'; end if;
  select * into p from public.properties where id = pid;
  select * into me from public.profiles where id = auth.uid();
  select public.short_name(pr.name) into landlord from public.profiles pr where pr.id = p.owner_id;
  select coalesce(jsonb_agg(jsonb_build_object('month', y.month, 'amount', y.amount, 'paid_on', y.paid_on,
           'on_time', y.paid_on is not null and y.paid_on <= public.due_in(y.month, p.due_day))
           order by y.month), '[]'::jsonb),
         count(*), count(*) filter (where y.paid_on is not null and y.paid_on <= public.due_in(y.month, p.due_day)),
         coalesce(sum(y.amount), 0)
    into rows, n, ontime, total
    from public.payments y
   where y.property_id = pid and y.kind = 'kira' and y.status = 'approved' and y.month between from_month and to_month;
  d := jsonb_build_object('tenant', me.name, 'property', p.name, 'addr', p.addr, 'landlord', landlord,
         'from', from_month, 'to', to_month, 'rows', rows, 'months', n, 'on_time', ontime, 'total', total, 'issued_at', now());
  c := upper(substr(md5(gen_random_uuid()::text), 1, 10));
  insert into public.rent_certificates (code, property_id, tenant_id, from_month, to_month, data) values (c, pid, auth.uid(), from_month, to_month, d);
  return jsonb_build_object('code', c, 'data', d);
end $$;
grant execute on function public.create_rent_certificate(text, text, text) to authenticated;

create or replace function public.karne_data(tid uuid, uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t public.tenancies; p public.properties; me public.profiles; landlord text; prev date; fm text; um text;
        rows jsonb; n int; ontime int; late int; avgd numeric; total numeric; taken numeric; refunded numeric; refunded_on text; deducted numeric; st text;
begin
  select * into t from public.tenancies where id = tid;
  select * into p from public.properties where id = t.property_id;
  select * into me from public.profiles where id = uid;
  select public.short_name(pr.name) into landlord from public.profiles pr where pr.id = p.owner_id;
  select max(c.ended_on) into prev from public.tenancies c where c.property_id = t.property_id and c.status = 'closed' and c.ended_on < t.started_on;
  fm := greatest(to_char(t.started_on, 'YYYY-MM'), coalesce(to_char(prev + 1, 'YYYY-MM'), ''));
  um := to_char(coalesce(t.ended_on, (now() at time zone 'Europe/Istanbul')::date), 'YYYY-MM');
  with y as (
    select x.month, x.amount, x.paid_on, x.paid_on - public.due_in(x.month, p.due_day) as delay
      from public.payments x
     where x.property_id = t.property_id and x.kind = 'kira' and x.status = 'approved' and x.month between fm and um
  )
  select coalesce(jsonb_agg(jsonb_build_object('month', y.month, 'amount', y.amount, 'paid_on', y.paid_on,
           'on_time', y.paid_on is not null and y.delay <= 0, 'delay', greatest(coalesce(y.delay, 0), 0)) order by y.month), '[]'::jsonb),
         count(*), count(*) filter (where y.paid_on is not null and y.delay <= 0), count(*) filter (where y.delay > 0),
         round(avg(y.delay) filter (where y.delay > 0), 1), coalesce(sum(y.amount), 0)
    into rows, n, ontime, late, avgd, total
    from y;
  taken := nullif(coalesce(t.deposit_start, 0), 0);
  if jsonb_typeof(t.move_out -> 'refunded') = 'object' then
    refunded := (t.move_out -> 'refunded' ->> 'amount')::numeric;
    refunded_on := t.move_out -> 'refunded' ->> 'date';
  end if;
  select coalesce(sum((d ->> 'amount')::numeric), 0) into deducted
    from jsonb_array_elements(case when jsonb_typeof(t.move_out -> 'deductions') = 'array' then t.move_out -> 'deductions' else '[]'::jsonb end) d;
  st := case when taken is null then 'yok' when refunded is null then 'kayit_yok' when deducted > 0 then 'kesinti' else 'iade' end;
  return jsonb_build_object('type', 'karne', 'tenant', me.name, 'property', p.name, 'addr', p.addr, 'landlord', landlord,
    'started_on', t.started_on, 'ended_on', t.ended_on, 'from', fm, 'to', um,
    'rows', rows, 'months', n, 'on_time', ontime, 'on_time_rate', case when n > 0 then round(100.0 * ontime / n) end,
    'late', late, 'avg_delay', avgd, 'total', total,
    'deposit', jsonb_build_object('status', st, 'taken', taken, 'refunded', refunded, 'refunded_on', refunded_on, 'deducted', deducted),
    'issued_at', now());
end $$;
revoke execute on function public.karne_data(uuid, uuid) from public, anon, authenticated;

