-- Otomatik tahakkuk önceki ayın 25'inde, ay ortası sözleşmede kıst kira, tek hatırlatma düzeni, sözleşme geçmişinde ortak gider günü.
--
-- 1. site_auto_run: ayın kira ve aidatı bir önceki ayın 25'inde yazılır (Mart kaydı 25 Şubat'ta). Böylece vade ayın 1–3'ü olsa da
--    "son ödemeden 3 gün önce" hatırlatması gider (kayıt artık hatırlatmadan önce vardır). 25'i kaçırılırsa (iş çalışmadıysa ya da ayar
--    sonradan açıldıysa) ayın içinde yine yazılır. run_day artık kullanılmaz (sütun eski istemci için kalır).
-- 2. AVM, depo, GYO: sözleşme ay ortasında başlar ya da biterse o ayın kirası ve ortak gideri gün oranında yazılır (20 Mart başlangıç →
--    Mart için 12/31). Vade sözleşme başlangıcından önceye düşmez. Yönetim yazılan tutarı elle değiştirebilir (guard_site_charges izin verir).
-- 3. daily_reminders (mülk sahibi tarafı): gecikme hatırlatması haftada bir yerine vadeden 5 ve 15 gün sonra; site ve AVM ile aynı düzen
--    (3 gün önce, son gün, 5 ve 15 gün sonra).
-- 4. site_unit_leases.aidat_due_day: ticari çıkışta birimin ortak gider günü de sözleşme geçmişine yazılır. Çıkışta gelecek ayın önceden
--    yazılmış, ödenmemiş otomatik kira ve ortak gideri silinir (25'i ile ayın sonu arasında ayrılan kiracı).
-- Yalnız sütun ekler ve işlevleri yeniler: eski kodla uyumlu, yeniden çalıştırılabilir.

alter table public.site_unit_leases add column if not exists aidat_due_day int;

/** Otomatik tahakkuk: hedef ay, bugün 25'i ya da sonrasıysa gelecek ay, değilse bu ay. Sitede aidatı tanımlı her daire; AVM, depo ve GYO'da
    kiracısı olan ve sözleşmesi o ay süren birimlerin kirası ve ortak gideri (ay ortası başlangıç ya da bitişte gün oranında). Vade: kira için
    birimin günü, yoksa kurumun kira günü; ortak gider için birimin ortak gider günü, yoksa kurumun ortak gider günü, yoksa kira günü; sözleşme
    başlangıcından önceye düşmez. Aynı ay için ikinci çalıştırma bir şey eklemez. */
create or replace function public.site_auto_run(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare a record;
        m0 date := case when extract(day from today) >= 25 then (date_trunc('month', today) + interval '1 month')::date else date_trunc('month', today)::date end;
        m text := to_char(m0, 'YYYY-MM');
        m1 date := (m0 + interval '1 month' - interval '1 day')::date;
        dm int := extract(day from (m0 + interval '1 month' - interval '1 day'))::int;
        n int := 0; k int; missing boolean;
begin
  for a in select s.*, o.sector, o.modules from public.site_auto s join public.organizations o on o.id = s.org_id and o.status = 'active'
           where s.enabled and o.sector in ('site','avm','depo','gyo')
             and coalesce(s.last_month, '') < m and m >= coalesce(s.start_month, m) loop
    missing := false;
    if a.sector = 'site' then
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on)
      select a.org_id, u.id, m, 'aidat', '', u.aidat, public.due_in(m, a.due_day)
      from public.site_units u where u.org_id = a.org_id and u.aidat > 0
      on conflict (unit_id, month, kind, title) do nothing;
      get diagnostics k = row_count;
      n := n + k;
    else
      -- Kiracısı olan ve sözleşmesi bu ay süren birimler; part: ayın sözleşmeli gün oranı (tam ay 1).
      create temporary table if not exists _auto_units (id uuid, rent numeric, currency text, rate numeric, mult numeric, aidat numeric, due date) on commit drop;
      alter table _auto_units add column if not exists aidat_due date;
      alter table _auto_units add column if not exists part numeric;
      truncate _auto_units;
      insert into _auto_units (id, rent, currency, rate, mult, aidat, due, aidat_due, part)
      select x.id, x.rent, x.currency, x.rate, x.mult, x.aidat,
             case when x.rd is not null then greatest(public.due_in(m, x.rd), x.starts) end,
             case when x.ad is not null then greatest(public.due_in(m, x.ad), x.starts) end,
             ((least(m1, coalesce(x.lease_end, m1)) - greatest(m0, coalesce(x.lease_start, m0)) + 1)::numeric / dm)
      from (select u.id, u.rent, u.currency, public.fx_rate(u.currency, today) as rate,
                   case when u.vat then 1.2 when u.stopaj then 0.8 else 1 end as mult, u.aidat, u.lease_start, u.lease_end,
                   coalesce(u.due_day, a.rent_due_day) as rd,
                   coalesce(u.aidat_due_day, case when a.rent_due_day is not null then a.due_day end) as ad,
                   greatest(m0, coalesce(u.lease_start, m0)) as starts
              from public.site_units u
             where u.org_id = a.org_id
               and (u.lease_start is null or u.lease_start <= m1) and (u.lease_end is null or u.lease_end >= m0)
               and (exists (select 1 from public.site_residents r where r.unit_id = u.id and r.role = 'kiraci')
                    or exists (select 1 from public.properties p join public.memberships mb on mb.property_id = p.id and mb.role = 'tenant' where p.site_unit_id = u.id))) x;
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, currency, fx, orig_amount, due_on)
      select a.org_id, x.id, m, 'kira', '', round(x.rent * x.part * x.rate * x.mult, 2), x.currency,
             case when x.currency <> 'TRY' then x.rate end,
             case when x.currency <> 'TRY' then (case when x.part = 1 then x.rent else round(x.rent * x.part, 2) end) end, x.due
      from _auto_units x where x.rent > 0 and x.rate is not null
      on conflict (unit_id, month, kind, title) do nothing;
      get diagnostics k = row_count;
      n := n + k;
      if 'ortak_gider' = any(a.modules) then
        insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on)
        select a.org_id, x.id, m, 'ortak_gider', '', case when x.part = 1 then x.aidat else round(x.aidat * x.part, 2) end, coalesce(x.aidat_due, x.due) from _auto_units x where x.aidat > 0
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

-- Aşağıdaki iki işlev önceki tanımlarının aynısıdır; daily_reminders'ta yalnız gecikme günleri (5 ve 15) değişti. site_tenant_moveout'ta
-- aidat_due_day sütunu yazılır ve birimin son kiracısı ayrılırken gelecek ayların önceden yazılmış, ödenmemiş otomatik kaydı silinir.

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

      -- Kira gecikti: vadeden 5 ve 15 gün sonra, iki tarafa (site ve AVM hatırlatmalarıyla aynı düzen)
      if ldue is not null and (lpaid is null or lpaid = 'rejected') and today - ldue in (5, 15)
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

create or replace function public.site_tenant_moveout(rid uuid, debt text default null, info jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.site_residents; u public.site_units; snap jsonb; pid uuid; lid uuid; res jsonb; i jsonb := coalesce(info, '{}'::jsonb);
        meth text; intr numeric; ded numeric; ref numeric; ret date; hand date; note text; cut text;
begin
  select * into r from public.site_residents where id = rid for update;
  if r.id is null or not public.org_can(r.org_id, 'residents.manage') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  if r.role <> 'kiraci' then raise exception 'Çıkış yalnız kiracı kaydı için' using errcode = '22023'; end if;
  select * into u from public.site_units where id = r.unit_id for update;
  -- Kayıt önceki ayın 25'inde yazıldığından, birimin son kiracısı ayrılırken gelecek ayların önceden yazılmış, hiç ödenmemiş otomatik
  -- kira ve ortak gider kayıtları silinir (ayrılan kiracıya borç olarak kalmaz, yeni kiracıya geçmez).
  if not exists (select 1 from public.site_residents o where o.unit_id = u.id and o.role = 'kiraci' and o.id <> rid) then
    delete from public.site_charges c
     where c.unit_id = u.id and c.kind in ('kira', 'ortak_gider') and c.status = 'open' and coalesce(c.paid_amount, 0) = 0 and c.receipt_path is null
       and c.month > to_char((now() at time zone 'Europe/Istanbul')::date, 'YYYY-MM');
  end if;
  snap := public.site_lease_snapshot(rid);
  if snap is null then
    return public.site_resident_leave(rid, debt) || jsonb_build_object('lease', null);
  end if;

  meth := nullif(btrim(coalesce(i->>'deposit_method', '')), '');
  if meth is not null and meth not in ('oran', 'aynen') then raise exception 'Depozito yöntemi geçersiz' using errcode = '22023'; end if;
  begin
    intr := coalesce(nullif(i->>'deposit_interest', '')::numeric, 0);
    ded  := coalesce(nullif(i->>'deposit_deducted', '')::numeric, 0);
    ref  := nullif(i->>'deposit_refund', '')::numeric;
    ret  := nullif(i->>'deposit_returned_on', '')::date;
    hand := nullif(i->>'handover_on', '')::date;
  exception when others then raise exception 'Tutar ya da tarih geçersiz' using errcode = '22023';
  end;
  if intr < 0 or ded < 0 or coalesce(ref, 0) < 0 then raise exception 'Tutarlar eksi olamaz' using errcode = '22023'; end if;
  note := left(coalesce(i->>'handover_note', ''), 1000);
  cut  := left(case when i ? 'deposit_cut_reason' then coalesce(i->>'deposit_cut_reason', '') else u.deposit_cut_reason end, 300);
  if not (i ? 'deposit_returned_on') then ret := u.deposit_returned_on; end if;
  if not (i ? 'deposit_refund') then ref := u.deposit_returned; end if;
  -- Depozito yoksa depozito alanları yazılmaz; teminat mektubu ve blokede yöntem, faiz ve iade tutarı yok.
  if u.deposit_amount is null then meth := null; intr := 0; ded := 0; ref := null; ret := null; cut := ''; end if;
  if u.deposit_amount is not null and u.deposit_kind <> 'nakit' then meth := null; intr := 0; ref := null; end if;

  select id into pid from public.site_periods where resident_id = rid and ended_at is null;
  insert into public.site_unit_leases (org_id, unit_id, period_id, tenant, rent, currency, turnover_rate, aidat, lease_start, lease_end, index_kind, index_rate,
      vat, stopaj, due_day, aidat_due_day, rent_start, deposit_amount, deposit_currency, deposit_kind, deposit_on, deposit_bank, deposit_until,
      deposit_method, deposit_interest, deposit_deducted, deposit_refund, deposit_returned_on, deposit_cut_reason, handover_on, handover_note)
  values (u.org_id, u.id, pid, r.name, u.rent, u.currency, u.turnover_rate, u.aidat, u.lease_start, u.lease_end, u.index_kind, u.index_rate,
      u.vat, u.stopaj, u.due_day, u.aidat_due_day, nullif(snap->>'rent_start', '')::numeric, u.deposit_amount, u.deposit_currency, u.deposit_kind, u.deposit_on, u.deposit_bank, u.deposit_until,
      meth, intr, ded, ref, ret, cut, hand, note)
  returning id into lid;

  res := public.site_resident_leave(rid, debt);

  update public.site_units set lease_start = null, lease_end = null, deposit_amount = null, deposit_currency = 'TRY', deposit_kind = 'nakit',
         deposit_on = null, deposit_bank = '', deposit_until = null, deposit_returned_on = null, deposit_returned = null, deposit_cut_reason = ''
   where id = u.id;
  perform public.audit('site.moveout', rid::text, jsonb_build_object('unit', u.id, 'lease', lid, 'deposit_method', meth));
  return res || jsonb_build_object('lease', lid);
end $$;
revoke execute on function public.site_tenant_moveout(uuid, text, jsonb) from public, anon;
grant execute on function public.site_tenant_moveout(uuid, text, jsonb) to authenticated;
