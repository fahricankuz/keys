-- Hatırlatmalarda dönem kuralı ve alıcı, boş mülk, kira artışı zamanı (denetim bulguları 1, 2, 3, 5, 7, 8).
--
-- 1. site_reminders ve site_malik_late: alıcı, tahakkuku uygulamada görebilen kişi olmalı (dönem kuralı: site_charge_ok, carried,
--    site_owed_ok). Önceki sakinin borcu yeni sakine bildirilmez; ayrılırken borcu üzerinde kalan eski sakine (owed_by_period) hatırlatma
--    kendi arşiv bağlantısıyla gider. Kural kopyalanmaz: site_charge_visible_to aynı işlevleri alıcının kimliğiyle değerlendirir.
-- 8. Kira, ortak gider ve ciro farkı kiracıya; aidat, yakıt, demirbaş ve özel toplama dairenin ödeyen rolüne (site_payer) gider
--    (site_leave_debts ile aynı). Başlık türü yazar (kira / ortak gider / ciro farkı / aidat / ödeme).
-- 2. daily_reminders: kiracılığı kapatılmış ve yenisi açılmamış mülkte hatırlatma gitmez; yeni kiracılıkta önceki dönemin gecikmesi sorulmaz.
-- 5. daily_reminders: süresi geçen konut sözleşmesi yıllık uzar (istemcideki normalize gibi); kira tutarı artış tarihine göre (rent_history).
-- 7. daily_reminders: kısmen ödenmiş kiranın kalanı için de 5 ve 15 gün sonra gecikme hatırlatması.
-- 3. AVM, depo, GYO: ayın kirası vade günündeki kiradır (site_rent_changes); birimin kirası değişince (kira artışı) yazılmış, ödenmemiş ve
--    elle değiştirilmemiş otomatik kira kayıtlarından vadesi henüz gelmemiş olanlar yeni kirayla güncellenir (ayrılan sakine bırakılan ya da
--    devredilen borca, vadesi geçmiş aya dokunulmaz).
-- Yalnız işlevleri ve bir tetikleyiciyi yeniler: eski istemciyle uyumlu, yeniden çalıştırılabilir.

/** Mülkün belirli bir gündeki kirası: o güne kadar geçerli olan son kira geçmişi kaydı; geçmiş yoksa mülkteki kira (istemcideki rentAt). */
create or replace function public.property_rent_at(pid text, d date, fallback numeric)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(
    (select h.amount from public.rent_history h where h.property_id = pid and h.from_date <= d order by h.from_date desc limit 1),
    (select h.amount from public.rent_history h where h.property_id = pid order by h.from_date limit 1),
    fallback)
$$;
revoke execute on function public.property_rent_at(text, date, numeric) from public, anon, authenticated;

/** İç işlev: kişi bu tahakkuku uygulamada görebilir mi (sc_read politikasının sakin kuralı, kişinin kimliğiyle). Zamanlanmış işler içindir. */
create or replace function public.site_charge_visible_to(cid uuid, uid uuid)
returns boolean language plpgsql volatile security definer set search_path = public as $$
declare prev text := current_setting('request.jwt.claim.sub', true); ok boolean;
begin
  if uid is null then return false; end if;
  perform set_config('request.jwt.claim.sub', uid::text, true);
  select public.site_role(c.unit_id) is not null
         and (c.carried or public.site_charge_ok(c.unit_id, c.month, c.created_at, c.status, c.paid_by))
         and public.site_owed_ok(c.unit_id, c.owed_by_period)
    into ok from public.site_charges c where c.id = cid;
  perform set_config('request.jwt.claim.sub', coalesce(prev, ''), true);
  return coalesce(ok, false);
end $$;
revoke execute on function public.site_charge_visible_to(uuid, uuid) from public, anon, authenticated;

/** Site, AVM, depo ve GYO hatırlatmaları: son ödemeden 3 gün önce, son gün, 5 ve 15 gün sonra. Alıcı: türün ödeyeni olan ve kaydı
    uygulamada görebilen sakin; ayrılırken borcu üzerinde kalan eski sakin. */
create or replace function public.site_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  with due as (
    select c.*, coalesce(c.due_on, (date_trunc('month', to_date(c.month, 'YYYY-MM')) + interval '1 month' - interval '1 day')::date) as last_day,
           public.unit_label(c.unit_id) as lbl
    from public.site_charges c
    join public.organizations o on o.id = c.org_id and o.status = 'active'
    where c.status in ('open','partial','rejected')
  ), stage as (
    select d.*, case today - d.last_day when -3 then 'soon' when 0 then 'due' when 5 then 'late' when 15 then 'late2' end as st
    from due d
  ), cand as (
    -- Birimin hesabı bağlı kişileri: doğrudan kayıtlı malik/kiracı ve bağlı mülkün kiracısı.
    select s.*, x.user_id, x.role from stage s
    join lateral (
      select r.user_id, r.role from public.site_residents r where r.unit_id = s.unit_id and r.user_id is not null
      union
      select m.user_id, 'kiraci' from public.properties p join public.memberships m on m.property_id = p.id and m.role = 'tenant'
       where p.site_unit_id = s.unit_id
    ) x on true
    where s.st is not null
  ), who as (
    select c.*, false as gone from cand c
     where c.owed_by_period is null   -- ayrılan sakinde kalan borç yalnız ona gider (öbür role ya da mülke bağlı yeni kiracıya değil)
       and c.role = case when c.kind in ('kira', 'ortak_gider', 'ciro') then 'kiraci' else public.site_payer(c.unit_id) end
       and public.site_charge_visible_to(c.id, c.user_id)
    union all
    -- Ayrılırken borcu üzerinde kalan eski sakin: kaydı kendi arşivinde görür.
    select s.*, pe.user_id, pe.role, true from stage s join public.site_periods pe on pe.id = s.owed_by_period
     where s.st is not null and pe.ended_at is not null and pe.user_id is not null
  )
  insert into public.notifications (user_id, title, body, url, tag)
  select distinct on (w.user_id, w.id) w.user_id,
         w.lbl || ': ' || case w.kind when 'kira' then 'kira' when 'ortak_gider' then 'ortak gider' when 'ciro' then 'ciro farkı' when 'aidat' then 'aidat' else 'ödeme' end
           || ' ' || case when w.st in ('late','late2') then 'gecikti' else 'günü yaklaşıyor' end,
         to_char(to_date(w.month, 'YYYY-MM'), 'MM.YYYY') || ' ' || public.charge_word(w.kind, w.title)
           || ' ' || public.fmt_tl(w.amount - case when w.status = 'partial' then w.paid_amount else 0 end)
           || case when w.st in ('late','late2') then ', son gün ' || to_char(w.last_day, 'DD.MM.YYYY') || ' idi.' else ', son gün ' || to_char(w.last_day, 'DD.MM.YYYY') || '.' end,
         case when w.gone then '/uygulama/arsiv?s=' || w.owed_by_period else '/uygulama/sitem' end, 'aidat-' || w.st || '-' || w.id
  from who w left join public.profiles pr on pr.id = w.user_id
  where coalesce((pr.settings ->> 'remindAidat')::boolean, true)
  order by w.user_id, w.id, w.gone desc
  on conflict do nothing;
  perform public.site_deposit_reminders(today);
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_reminders(date) from public, anon, authenticated;

/** Konut sitesi: aidatı kiracının ödediği dairede malike gecikme bildirimi (5–40 gün). Yalnız malikin uygulamada görebildiği kayıt
    (önceki malikin dönemindeki borç daireyi yeni alana bildirilmez). */
create or replace function public.site_malik_late(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  insert into public.notifications (user_id, title, body, url, tag)
  select distinct on (r.user_id, c.id) r.user_id,
         public.unit_label(c.unit_id) || ': kiracı aidatı ödemedi',
         o.name || ' · ' || to_char(to_date(c.month, 'YYYY-MM'), 'MM.YYYY') || ' ' || public.charge_word(c.kind, c.title) || ' '
           || public.fmt_tl(c.amount - case when c.status = 'partial' then c.paid_amount else 0 end)
           || ' henüz ödenmedi; son gün ' || to_char(c.last_day, 'DD.MM.YYYY') || ' idi.',
         '/uygulama/sitem', 'aidat-malik-late-' || c.id
  from (select x.*, coalesce(x.due_on, (date_trunc('month', to_date(x.month, 'YYYY-MM')) + interval '1 month' - interval '1 day')::date) as last_day
          from public.site_charges x where x.status in ('open','partial','rejected')) c
  join public.organizations o on o.id = c.org_id and o.status = 'active' and o.sector = 'site'
  join public.site_residents r on r.unit_id = c.unit_id and r.role = 'malik' and r.user_id is not null
  left join public.profiles pr on pr.id = r.user_id
  where today - c.last_day between 5 and 40
    and public.site_payer(c.unit_id) = 'kiraci'
    and coalesce((pr.settings ->> 'malikAidat')::boolean, true)
    and not exists (select 1 from public.notifications n where n.user_id = r.user_id and n.tag = 'aidat-malik-late-' || c.id)
    and public.site_charge_visible_to(c.id, r.user_id)
  on conflict do nothing;
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_malik_late(date) from public, anon, authenticated;


-- Mülk sahibi tarafı: önceki tanımın (tahakkuk_kist_hatirlatma) aynısı; boş mülk, açık kiracılık sınırı, yıllık uzayan sözleşme,
-- artış tarihine göre kira ve kısmi ödeme değişti.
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
  ce     date;   -- sözleşme bitişi: süresi geçen konut sözleşmesi yıllık uzar (istemcideki normalize ile aynı)
  rent   numeric;
  topen  date;   -- açık kiracılığın başlangıcı
  vacant boolean; -- kiracılığı kapatılmış, yenisi açılmamış: kira ve sözleşme hatırlatması yok (DASK sürer)
  n      int := 0;
  before int;
begin
  select count(*) into before from public.notifications;

  for p in select * from public.properties loop
    continue when p.start_date > today;                      -- sözleşme henüz başlamadı
    -- Kiracılığı kapatılmış ve yenisi açılmamış (boş) mülk: kira beklenmez, hatırlatma ve gecikme gitmez.
    select t.started_on into topen from public.tenancies t where t.property_id = p.id and t.status = 'open';
    vacant := topen is null and exists (select 1 from public.tenancies t where t.property_id = p.id and t.status = 'closed');
    ce := p.contract_end;
    while ce is not null and ce < today loop   -- 29 Şubat istemcideki gibi ertesi yıl 1 Mart olur
      ce := case when to_char(ce, 'MM-DD') = '02-29' then (ce + interval '1 year' + interval '1 day')::date else (ce + interval '1 year')::date end;
    end loop;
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
    -- Gecikmesi bakılan vade açık kiracılıktan önceyse (yeni kiracı) önceki dönemin kirası sorulmaz.
    if topen is not null and ldue < topen then ldue := null; end if;
    soon := case when due >= today then due
                 else public.due_in(to_char(today + interval '1 month', 'YYYY-MM'), p.due_day) end;
    select status into spaid from public.payments where property_id = p.id and month = to_char(soon, 'YYYY-MM') and kind = 'kira';
    rent := public.property_rent_at(p.id, soon, p.rent);   -- yaklaşan vadedeki kira (artış tarihinden sonra yeni kira)

    for mb in select * from public.memberships where property_id = p.id loop
      select settings into s from public.profiles where id = mb.user_id;

      -- Ayarlardan kapatılan hatırlatma türleri atlanır (varsayılan açık).
      -- Kira günü yaklaşıyor: kiracıya ve mülk sahibine (ödeme henüz yoksa).
      if not vacant and spaid is null and coalesce((s ->> 'remindRent')::boolean, true)
         and soon - today = coalesce((s ->> 'rentDays')::int, 3) and soon <= ce then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id,
                case when mb.role = 'tenant' then 'Kira günü yaklaşıyor' else p.name || ': kira günü yaklaşıyor' end,
                case when mb.role = 'tenant'
                     then p.name || ': ' || public.fmt_tl(rent) || ', son gün ' || to_char(soon, 'DD.MM.YYYY') || '.'
                     else public.fmt_tl(rent) || ' kira ' || to_char(soon, 'DD.MM.YYYY') || ' tarihinde ödenecek; henüz dekont yok.' end,
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'rent-soon-' || p.id)
        on conflict do nothing;
      end if;

      -- Kira günü (kiracı; ödeme henüz yoksa)
      if not vacant and mb.role = 'tenant' and paid is null and due = today and coalesce((s ->> 'remindRent')::boolean, true) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, 'Bugün kira günü', p.name || ': ' || public.fmt_tl(rent) || '. Ödeyince dekontu yükle.',
                '#/kiraci/odemeler', 'rent-due-' || p.id)
        on conflict do nothing;
      end if;

      -- Kira gecikti: vadeden 5 ve 15 gün sonra, iki tarafa (site ve AVM hatırlatmalarıyla aynı düzen)
      if not vacant and ldue is not null and (lpaid is null or lpaid in ('rejected', 'partial')) and today - ldue in (5, 15)
         and coalesce((s ->> 'lateNotice')::boolean, true) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id,
                case when mb.role = 'tenant' then 'Kira gecikti' else p.name || ': kira gecikti' end,
                to_char(ldue, 'DD.MM.YYYY') || case when lpaid = 'partial' then ' vadeli kiranın kalanı ' else ' vadeli kira ' end || (today - ldue) || ' gündür ödenmedi.',
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'rent-late-' || p.id)
        on conflict do nothing;
      end if;

      -- Sözleşme yenileme
      if not vacant and coalesce((s ->> 'remindRenew')::boolean, true)
         and ce - today in (coalesce((s ->> 'renewDays')::int, 60), 30, 7) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, p.name || ': sözleşme yenileme',
                'Sözleşme ' || to_char(ce, 'DD.MM.YYYY') || ' tarihinde yenileniyor (' || (ce - today) || ' gün).',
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

-- Otomatik tahakkuk: önceki tanımın (tahakkuk_uzlasma) aynısı; kira, vade günündeki kiradır.
/** Otomatik tahakkuk: hedef ay, bugün 25'i ya da sonrasıysa gelecek ay, değilse bu ay. Hedef ay yazılmadıysa yazar; yazıldıysa (25'inden
    ay sonuna kadar ve ayın 1'inde) değişiklikleri uygular. Sitede aidatı tanımlı her daire; AVM, depo ve GYO'da kiracısı olan ve sözleşmesi o ay
    süren birimlerin kirası ve ortak gideri (ay ortası başlangıç ya da bitişte gün oranında). Vade: kira için birimin günü, yoksa kurumun kira
    günü; ortak gider için birimin ortak gider günü, yoksa kurumun ortak gider günü, yoksa kira günü; sözleşme başlangıcından önceye düşmez. */
create or replace function public.site_auto_run(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare a record;
        dd int := extract(day from today)::int;
        m0 date := case when extract(day from today) >= 25 then (date_trunc('month', today) + interval '1 month')::date else date_trunc('month', today)::date end;
        m text := to_char(m0, 'YYYY-MM');
        m1 date := (m0 + interval '1 month' - interval '1 day')::date;
        dm int := extract(day from (m0 + interval '1 month' - interval '1 day'))::int;
        n int := 0; k int;
begin
  create temporary table if not exists _auto_exp (unit_id uuid, kind text, base numeric, mult numeric, currency text, rate numeric, due date, raw numeric) on commit drop;
  create temporary table if not exists _auto_ins (unit_id uuid, kind text, amount numeric) on commit drop;
  for a in select s.*, o.sector, o.modules from public.site_auto s join public.organizations o on o.id = s.org_id and o.status = 'active'
           where s.enabled and o.sector in ('site','avm','depo','gyo') and m >= coalesce(s.start_month, m)
             and (coalesce(s.last_month, '') < m or (s.last_month = m and (dd >= 25 or dd = 1))) loop
    truncate _auto_exp; truncate _auto_ins;
    if a.sector = 'site' then
      insert into _auto_exp select u.id, 'aidat', u.aidat, 1, 'TRY', 1, public.due_in(m, a.due_day), u.aidat
        from public.site_units u where u.org_id = a.org_id and u.aidat > 0;
    else
      insert into _auto_exp
      select x.id, y.kind,
             case when x.part = 1 then y.amt else round(y.amt * x.part, 2) end,
             case when y.kind = 'kira' then x.mult else 1 end,
             case when y.kind = 'kira' then x.currency else 'TRY' end,
             case when y.kind = 'kira' then x.rate else 1 end,
             case when y.kind = 'kira' then x.due else coalesce(x.aidat_due, x.due) end,
             y.amt * x.part
      from (select u.id, u.currency, public.fx_rate(u.currency, today) as rate,
                   case when u.vat then 1.2 when u.stopaj then 0.8 else 1 end as mult, u.rent, u.aidat,
                   case when coalesce(u.due_day, a.rent_due_day) is not null then greatest(public.due_in(m, coalesce(u.due_day, a.rent_due_day)), greatest(m0, coalesce(u.lease_start, m0))) end as due,
                   case when coalesce(u.aidat_due_day, case when a.rent_due_day is not null then a.due_day end) is not null
                        then greatest(public.due_in(m, coalesce(u.aidat_due_day, case when a.rent_due_day is not null then a.due_day end)), greatest(m0, coalesce(u.lease_start, m0))) end as aidat_due,
                   ((least(m1, coalesce(u.lease_end, m1)) - greatest(m0, coalesce(u.lease_start, m0)) + 1)::numeric / dm) as part
              from public.site_units u
             where u.org_id = a.org_id
               and (u.lease_start is null or u.lease_start <= m1) and (u.lease_end is null or u.lease_end >= m0)
               and (exists (select 1 from public.site_residents r where r.unit_id = u.id and r.role = 'kiraci')
                    or exists (select 1 from public.properties p join public.memberships mb on mb.property_id = p.id and mb.role = 'tenant' where p.site_unit_id = u.id))) x
      -- Kira: vade günündeki kira (artış tarihinden önceki aylar eski kiradan; mülk sahibi tarafındaki rentAt ile aynı kural).
      cross join lateral (values ('kira', public.site_unit_rent_at(x.id, coalesce(x.due, m0))), ('ortak_gider', x.aidat)) as y(kind, amt)
      where y.amt > 0 and (y.kind = 'kira' or 'ortak_gider' = any(a.modules));
    end if;

    -- 1. Eksik kayıt: iş bu ay bu birim ve tür için daha önce yazmadıysa (yönetimin sildiği yeniden yazılmaz).
    with ins as (
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, currency, fx, orig_amount, due_on)
      select a.org_id, e.unit_id, m, e.kind, '',
             case when e.kind <> 'kira' then e.base else round(e.raw * e.rate * e.mult, 2) end,
             e.currency, case when e.currency <> 'TRY' then e.rate end, case when e.currency <> 'TRY' then e.base end, e.due
      from _auto_exp e
      where e.rate is not null
        and not exists (select 1 from public.site_auto_written w where w.unit_id = e.unit_id and w.month = m and w.kind = e.kind)
        -- Bu migration'dan önce yazılmış ayın notu yoktur: yönetimin sildiği kayıt yeniden yazılmasın diye o ay yalnız açıkken eksik yazılır.
        and (coalesce(a.last_month, '') < m or exists (select 1 from public.site_auto_written w where w.org_id = a.org_id and w.month = m))
      on conflict (unit_id, month, kind, title) do nothing
      returning unit_id, kind, amount)
    insert into _auto_ins select * from ins;
    get diagnostics k = row_count;
    n := n + k;
    insert into public.site_auto_written (org_id, unit_id, month, kind, currency, base, mult, amount, due)
    select a.org_id, e.unit_id, m, e.kind, e.currency, e.base, e.mult, i.amount, e.due
    from _auto_exp e left join _auto_ins i on i.unit_id = e.unit_id and i.kind = e.kind
    where e.rate is not null
      and (coalesce(a.last_month, '') < m or exists (select 1 from public.site_auto_written w where w.org_id = a.org_id and w.month = m))
    on conflict (unit_id, month, kind) do nothing;

    -- 2. Değişen tutar ya da vade: ödenmemiş, dekontsuz ve elle değiştirilmemiş kayıt güncellenir.
    with up as (
      update public.site_charges c
         set amount = case when e.kind <> 'kira' then e.base else round(e.raw * e.rate * e.mult, 2) end, currency = e.currency,
             fx = case when e.currency <> 'TRY' then e.rate end, orig_amount = case when e.currency <> 'TRY' then e.base end, due_on = e.due
        from _auto_exp e, public.site_auto_written w
       where w.unit_id = e.unit_id and w.month = m and w.kind = e.kind and w.amount is not null
         and c.unit_id = e.unit_id and c.month = m and c.kind = e.kind and c.title = ''
         and c.status = 'open' and coalesce(c.paid_amount, 0) = 0 and c.receipt_path is null
         and c.amount = w.amount and c.due_on is not distinct from w.due
         and e.rate is not null and (e.base <> w.base or e.mult <> w.mult or e.currency is distinct from w.currency or e.due is distinct from w.due)
      returning c.unit_id, c.kind, c.amount, c.due_on)
    update public.site_auto_written w set currency = e.currency, base = e.base, mult = e.mult, amount = up.amount, due = up.due_on
      from up, _auto_exp e
     where w.unit_id = up.unit_id and w.kind = up.kind and w.month = m and e.unit_id = up.unit_id and e.kind = up.kind;

    -- 3. Artık uygun değil: ödenmemiş, dekontsuz ve elle değiştirilmemiş kayıt silinir (yeniden uygun olursa tekrar yazılır).
    with del as (
      delete from public.site_charges c using public.site_auto_written w
       where w.org_id = a.org_id and w.month = m and w.amount is not null
         and c.unit_id = w.unit_id and c.month = m and c.kind = w.kind and c.title = ''
         and c.status = 'open' and coalesce(c.paid_amount, 0) = 0 and c.receipt_path is null
         and c.amount = w.amount and c.due_on is not distinct from w.due
         and not exists (select 1 from _auto_exp e where e.unit_id = w.unit_id and e.kind = w.kind)
      returning c.unit_id, c.kind)
    delete from public.site_auto_written w using del where w.unit_id = del.unit_id and w.kind = del.kind and w.month = m;

    -- Kuru henüz olmayan dövizli birim varsa ay kapanmaz; iş ertesi gün yalnız eksikleri yazar.
    if not exists (select 1 from _auto_exp e where e.rate is null) and coalesce(a.last_month, '') < m then
      update public.site_auto set last_month = m where org_id = a.org_id;
    end if;
  end loop;
  return n;
end $$;
revoke execute on function public.site_auto_run(date) from public, anon, authenticated;

/** İç işlev: birimin kirası değişince (old_rent → birimdeki kira) işin yazdığı, vadesi henüz gelmemiş, ödenmemiş, dekontsuz, elle
    değiştirilmemiş, ayrılan sakine bırakılmamış ve devredilmemiş kira kayıtları vade günündeki kirayla yeniden hesaplanır. Gün oranı
    kaydın kendisinden (yazılan tutar / eski kira), kur ve KDV/stopaj çarpanı kayıttan alınır; döviz cinsi değiştiyse kayda dokunulmaz
    (site_auto_run uzlaştırır). Vadesi geçmiş aylar ve borçlar eski kirada kalır. */
create or replace function public.site_auto_rent_refresh(unit uuid, old_rent numeric)
returns int language plpgsql security definer set search_path = public as $$
declare u public.site_units; w record; v_rent numeric; v_part numeric; v_base numeric; v_rate numeric; v_amt numeric; n int := 0;
        today date := (now() at time zone 'Europe/Istanbul')::date;
begin
  select * into u from public.site_units where id = unit;
  if u.id is null or not (old_rent > 0) then return 0; end if;
  for w in select aw.*, c.id as cid, c.fx as cfx from public.site_auto_written aw
             join public.site_charges c on c.unit_id = aw.unit_id and c.month = aw.month and c.kind = aw.kind and c.title = ''
            where aw.unit_id = unit and aw.kind = 'kira' and aw.amount is not null
              and c.status = 'open' and coalesce(c.paid_amount, 0) = 0 and c.receipt_path is null
              and c.owed_by_period is null and not c.carried
              and c.amount = aw.amount and c.due_on is not distinct from aw.due
              and coalesce(aw.due, (to_date(aw.month, 'YYYY-MM') + interval '1 month' - interval '1 day')::date) >= today
              and aw.currency is not distinct from u.currency loop
    v_rent := public.site_unit_rent_at(unit, coalesce(w.due, to_date(w.month, 'YYYY-MM')));
    continue when not (v_rent > 0);
    v_part := w.base / old_rent;
    continue when v_part <= 0 or v_part > 1;                 -- kayıt eski kiradan yazılmamış: dokunulmaz
    v_base := case when w.base = old_rent then v_rent else round(v_rent * v_part, 2) end;
    continue when v_base = w.base;
    v_rate := case when w.currency <> 'TRY' then coalesce(w.cfx, public.fx_rate(w.currency, today)) else 1 end;
    continue when v_rate is null;
    v_amt := round(v_base * v_rate * w.mult, 2);
    update public.site_charges set amount = v_amt, orig_amount = case when w.currency <> 'TRY' then v_base end where id = w.cid;
    update public.site_auto_written set base = v_base, amount = v_amt where unit_id = unit and month = w.month and kind = 'kira';
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.site_auto_rent_refresh(uuid, numeric) from public, anon, authenticated;

/** Birimin kirası değişince (kira artışı ya da düzeltme) otomatik kira kayıtları güncellenir. Tahakkuk yetkisi olmayan yönetici için
    kayıtlara dokunulmaz (guard_site_charges zaten izin vermezdi). */
create or replace function public.site_unit_rent_sync()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.rent is distinct from old.rent and (auth.uid() is null or public.is_admin() or public.org_can(new.org_id, 'charges.manage')) then
    perform public.site_auto_rent_refresh(new.id, old.rent);
  end if;
  return null;
end $$;
revoke execute on function public.site_unit_rent_sync() from public, anon, authenticated;
drop trigger if exists site_unit_rent_sync on public.site_units;
create trigger site_unit_rent_sync after update of rent on public.site_units for each row execute function public.site_unit_rent_sync();
