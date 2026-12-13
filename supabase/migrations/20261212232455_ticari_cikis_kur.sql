-- Ticari çıkış ve yeni kiracı, sözleşmesi bitmiş birim uyarısı, dövizli kirada vade günü kuru.
--
-- 1. AVM, depo, GYO: birimin son kiracısı ay ortasında çıkınca (teslim günü) o ayın otomatik kira ve ortak gider kaydı gün oranına iner
--    ve ayrılan kiracının kaydı olarak kapatılır. Aynı ay sözleşmesi başlayan yeni kiracıya her gün çalışan iş başlangıçtan ay sonuna
--    kıst kayıt yazar (eskiden ayın 2'sinden sonra gelen kiracıya o ay yazılmıyordu ve aynı ay için ikinci kayıt eklenemiyordu).
-- 2. Sözleşmesi bitmiş ama kiracısı birimde duran birim: otomatik kira yazılmaz; yönetime 1, 15 ve 30 gün sonra uyarı gider.
-- 3. Dövizli kira: kayıt önceki ayın 25'inde tahmini kurla yazılır; vade günü, ödenmemiş ve elle değiştirilmemiş kaydın TL tutarı vade
--    gününden önceki son TCMB satış kuruyla kesinleşir (o gün geçerli kur; TCMB kuru bir önceki iş günü açıklar). Önceden ödenen kayda
--    dokunulmaz. site_charges.fx_estimate kurun henüz kesinleşmediğini ekrana söyler; kişi tutarı, kuru ya da vadeyi değiştirince kalkar
--    (guard_site_charges; işareti yalnız sunucu koyar). Sistem işlemleri anahtar.system ayarıyla işaretlenir. Vade yoksa ayın son günü kesinleşir; o günün kuru gecikmişse ertesi gün denenir.
-- Çıkışta kayıt kapanışı tahakkuk yetkisinden bağımsızdır; teslim günü geçmiş bir aya girilirse sonraki otomatik kayıtlar da silinir,
-- henüz yazılmamış bir aya düşerse çıkış reddedilir.
-- 4. Sakin ayrılışında borç ataması (site_resident_leave) sistem işlemi: yalnız sakin yetkisi olan yönetici "borç eski sakinde kalsın"
--    seçince kayıt koruması (guard_site_charges) ayrılışı reddediyordu.
-- Yalnız sütun ekler ve işlevleri yeniler: eski istemciyle uyumlu, yeniden çalıştırılabilir.

alter table public.site_auto_written add column if not exists fx_day date;   -- dövizli kiranın kurunun kesinleştiği gün
-- Ekranda "tahmini kur, vade günü kesinleşir" notu: otomatik yazılan dövizli kira kurunun henüz kesinleşmediğini gösterir.
alter table public.site_charges add column if not exists fx_estimate boolean not null default false;

/** İç işlev: kuru tahmini (fx_estimate) dövizli kira vadesi gelince TL tutarı vade gününden önceki son TCMB satış kuruyla bir kez
    kesinleşir (vade yoksa ayın son günü). Vadeden önceki iş gününün kuru henüz gelmemişse (kur eşitlemesi gecikti) ertesi gün yeniden
    denenir; tatil için en çok bir hafta beklenir. Ödenmiş, dekontu gelmiş ya da elle değiştirilmiş kayıtta işaret yoktur (guard_site_charges kaldırır). */
create or replace function public.site_auto_fx_fix(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare c record; d date; v_rate numeric; v_mult numeric; v_amt numeric; n int := 0;
begin
  for c in select x.*, aw.mult as wmult, aw.unit_id as wunit from public.site_charges x
             left join public.site_auto_written aw on aw.unit_id = x.unit_id and aw.month = x.month and aw.kind = x.kind and x.title = '' and aw.amount = x.amount
            where x.fx_estimate and x.kind = 'kira' and x.currency <> 'TRY' and x.status = 'open' and coalesce(x.paid_amount, 0) = 0
              and x.receipt_path is null and x.orig_amount > 0 and x.fx > 0
              and coalesce(x.due_on, (to_date(x.month, 'YYYY-MM') + interval '1 month' - interval '1 day')::date) <= today loop
    d := coalesce(c.due_on, (to_date(c.month, 'YYYY-MM') + interval '1 month' - interval '1 day')::date);
    -- Beklenen kur: vadeden önceki iş günü (pazartesi vadesi → cuma). Gelmediyse ertesi gün yeniden; tatil için en çok bir hafta beklenir.
    continue when not exists (select 1 from public.fx_rates r where r.currency = c.currency
                                and r.day >= d - case extract(isodow from d)::int when 1 then 3 when 7 then 2 else 1 end) and today < d + 7;
    v_rate := public.fx_rate(c.currency, d - 1);
    continue when v_rate is null;
    v_mult := coalesce(c.wmult, round(c.amount / (c.orig_amount * c.fx), 1));
    v_amt := round(c.orig_amount * v_rate * v_mult, 2);
    update public.site_charges set amount = v_amt, fx = v_rate, fx_estimate = false where id = c.id;
    if c.wunit is not null then
      update public.site_auto_written set amount = v_amt, fx_day = d where unit_id = c.unit_id and month = c.month and kind = c.kind;
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.site_auto_fx_fix(date) from public, anon, authenticated;


-- Tahakkuk koruması: önceki tanımın aynısı; elle tutar, kur ya da vade değişince tahmini kur işareti kalkar.
create or replace function public.guard_site_charges()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  approve boolean := public.org_can(new.org_id, 'payments.approve');
  manage boolean := public.org_can(new.org_id, 'charges.manage');
begin
  new.updated_at := now();
  -- Sistem işlemi (çıkışta kayıt kapanışı, kira değişince yenileme; anahtar.system): kişinin değişikliği sayılmaz.
  if current_setting('anahtar.system', true) = 'on' then return new; end if;
  -- Tahmini kur işaretini yalnız sunucu koyar; kişi tutarı, kuru ya da vadeyi değiştirince kalkar (kur artık kendiliğinden kesinleşmez).
  if auth.uid() is not null then
    new.fx_estimate := old.fx_estimate and new.amount is not distinct from old.amount and new.fx is not distinct from old.fx
                       and new.due_on is not distinct from old.due_on;
  end if;
  if auth.uid() is null or public.is_admin() then return new; end if;
  if new.org_id <> old.org_id or new.unit_id <> old.unit_id then raise exception 'Tahakkuk taşınamaz' using errcode = '42501'; end if;
  if not manage and (new.amount <> old.amount or new.kind <> old.kind or new.title <> old.title or new.month <> old.month
                     or new.currency <> old.currency or new.fx is distinct from old.fx or new.orig_amount is distinct from old.orig_amount
                     or new.due_on is distinct from old.due_on) then
    raise exception 'Tahakkuku yalnızca yönetim değiştirebilir' using errcode = '42501';
  end if;
  if approve then return new; end if;
  if manage and new.status = old.status and new.paid_amount = old.paid_amount then return new; end if;
  if old.status = 'paid' then raise exception 'Ödenmiş tahakkuk değiştirilemez' using errcode = '42501'; end if;
  if new.status <> 'review' then raise exception 'Ödemeyi yalnızca yönetim onaylayabilir' using errcode = '42501'; end if;
  if new.paid_amount <= 0 then raise exception 'Ödenen tutarı yaz' using errcode = '22023'; end if;
  new.paid_by := auth.uid();
  new.reject_reason := null;
  new.method := 'dekont';
  return new;
end $$;

/** Tahakkuk ekleme koruması (önceki tanımın aynısı): kişinin yazdığı kayıtta tahmini kur işareti olmaz. */
create or replace function public.guard_site_charge_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.amount is null or new.amount <= 0 then
    raise exception 'Tutar sıfırdan büyük olmalı' using errcode = '22023';
  end if;
  if auth.uid() is not null and coalesce(current_setting('anahtar.system', true), '') <> 'on' then new.fx_estimate := false; end if;
  return new;
end $$;
revoke execute on function public.guard_site_charge_insert() from public, anon, authenticated;

-- Kira değişince yenileme (önceki tanımın aynısı): sistem işlemi olarak çalışır, tahmini kur işareti korunur.
create or replace function public.site_unit_rent_sync()
returns trigger language plpgsql security definer set search_path = public as $$
declare prev text;
begin
  if new.rent is distinct from old.rent and (auth.uid() is null or public.is_admin() or public.org_can(new.org_id, 'charges.manage')) then
    prev := current_setting('anahtar.system', true);
    perform set_config('anahtar.system', 'on', true);
    perform public.site_auto_rent_refresh(new.id, old.rent);
    perform set_config('anahtar.system', coalesce(prev, ''), true);
  end if;
  return null;
end $$;
revoke execute on function public.site_unit_rent_sync() from public, anon, authenticated;

/** AVM, depo, GYO: sözleşmesi bitmiş ama kiracı kaydı duran birim için yönetime (birim yetkisi) 1, 15 ve 30 gün sonra uyarı. */
create or replace function public.site_lease_overstay_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  insert into public.notifications (user_id, title, body, url, tag)
  select p.u, public.unit_label(u.id) || ': sözleşme bitti, kiracı birimde',
         'Sözleşme ' || to_char(u.lease_end, 'DD.MM.YYYY') || ' tarihinde bitti ama kiracı kaydı birimde. Sözleşmeyi uzat ya da çıkışı kaydet.',
         '/uygulama/site/birimler', 'lease-over-' || u.id || '-' || u.lease_end || '-' || (today - u.lease_end)
  from public.site_units u
  join public.organizations o on o.id = u.org_id and o.status = 'active' and o.sector in ('avm', 'depo', 'gyo')
  cross join lateral public.org_people(u.org_id, 'units.manage') p(u)
  where u.lease_end is not null and (today - u.lease_end) in (1, 15, 30)
    and (exists (select 1 from public.site_residents r where r.unit_id = u.id and r.role = 'kiraci')
         or exists (select 1 from public.properties pr join public.memberships mb on mb.property_id = pr.id and mb.role = 'tenant' where pr.site_unit_id = u.id))
  on conflict do nothing;
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_lease_overstay_reminders(date) from public, anon, authenticated;

/** (Önceki tanımın aynısı; sözleşmesi bitmiş birim uyarısı eklendi.) Site, AVM, depo ve GYO hatırlatmaları: son ödemeden 3 gün önce, son gün, 5 ve 15 gün sonra. Alıcı: türün ödeyeni olan ve kaydı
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
  perform public.site_lease_overstay_reminders(today);
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_reminders(date) from public, anon, authenticated;

/** Otomatik tahakkuk (önceki tanımın aynısı; 4. ve 5. adımlar yeni): hedef ay, bugün 25'i ya da sonrasıysa gelecek ay, değilse bu ay. Hedef ay yazılmadıysa yazar; yazıldıysa (25'inden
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
        cm text := to_char(today, 'YYYY-MM'); c0 date := date_trunc('month', today)::date;
        c1 date := (date_trunc('month', today) + interval '1 month' - interval '1 day')::date;
        cdm int := extract(day from (date_trunc('month', today) + interval '1 month' - interval '1 day'))::int;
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
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, currency, fx, orig_amount, due_on, fx_estimate)
      select a.org_id, e.unit_id, m, e.kind, '',
             case when e.kind <> 'kira' then e.base else round(e.raw * e.rate * e.mult, 2) end,
             e.currency, case when e.currency <> 'TRY' then e.rate end, case when e.currency <> 'TRY' then e.base end, e.due, e.currency <> 'TRY'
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
      -- Kuru kesinleşmiş kayıt (vade değişmediyse) kesinleşen kurla kalır.
      update public.site_charges c
         set amount = case when e.kind <> 'kira' then e.base
                           else round(e.raw * case when w.fx_day is not null and e.due is not distinct from w.due and e.currency = w.currency then c.fx else e.rate end * e.mult, 2) end,
             currency = e.currency,
             fx = case when e.currency <> 'TRY' then case when w.fx_day is not null and e.due is not distinct from w.due and e.currency = w.currency then c.fx else e.rate end end,
             orig_amount = case when e.currency <> 'TRY' then e.base end, due_on = e.due,
             fx_estimate = e.currency <> 'TRY' and not (w.fx_day is not null and e.due is not distinct from w.due and e.currency = w.currency)
        from _auto_exp e, public.site_auto_written w
       where w.unit_id = e.unit_id and w.month = m and w.kind = e.kind and w.amount is not null
         and c.unit_id = e.unit_id and c.month = m and c.kind = e.kind and c.title = ''
         and c.status = 'open' and coalesce(c.paid_amount, 0) = 0 and c.receipt_path is null
         and c.amount = w.amount and c.due_on is not distinct from w.due
         and e.rate is not null and (e.base <> w.base or e.mult <> w.mult or e.currency is distinct from w.currency or e.due is distinct from w.due)
      returning c.unit_id, c.kind, c.amount, c.due_on)
    update public.site_auto_written w set currency = e.currency, base = e.base, mult = e.mult, amount = up.amount, due = up.due_on,
           fx_day = case when up.due_on is not distinct from w.due and e.currency = w.currency then w.fx_day end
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

  -- 4. Ay içinde gelen kiracı (AVM, depo, GYO): bu ay zaten yazılmışsa, sözleşmesi bu ay başlayan ve bu ay için kaydı yazılmamış birime
  --    başlangıçtan ay sonuna kıst kira ve ortak gider yazılır (önceki kiracının o ayki kaydı çıkışta kapatılır; site_tenant_moveout).
  for a in select s.*, o.modules from public.site_auto s join public.organizations o on o.id = s.org_id and o.status = 'active'
           where s.enabled and o.sector in ('avm','depo','gyo') and coalesce(s.last_month, '') >= cm and cm >= coalesce(s.start_month, cm) loop
    truncate _auto_exp; truncate _auto_ins;
    insert into _auto_exp
    select x.id, y.kind,
           case when x.part = 1 then y.amt else round(y.amt * x.part, 2) end,
           case when y.kind = 'kira' then x.mult else 1 end,
           case when y.kind = 'kira' then x.currency else 'TRY' end,
           case when y.kind = 'kira' then x.rate else 1 end,
           case when y.kind = 'kira' then x.due else coalesce(x.aidat_due, x.due) end,
           y.amt * x.part
    from (select u.id, u.currency, public.fx_rate(u.currency, today) as rate,
                 case when u.vat then 1.2 when u.stopaj then 0.8 else 1 end as mult, u.aidat,
                 case when coalesce(u.due_day, a.rent_due_day) is not null then greatest(public.due_in(cm, coalesce(u.due_day, a.rent_due_day)), u.lease_start) end as due,
                 case when coalesce(u.aidat_due_day, case when a.rent_due_day is not null then a.due_day end) is not null
                      then greatest(public.due_in(cm, coalesce(u.aidat_due_day, case when a.rent_due_day is not null then a.due_day end)), u.lease_start) end as aidat_due,
                 ((least(c1, coalesce(u.lease_end, c1)) - u.lease_start + 1)::numeric / cdm) as part
            from public.site_units u
           where u.org_id = a.org_id and u.lease_start between c0 and c1 and (u.lease_end is null or u.lease_end >= u.lease_start)
             and (exists (select 1 from public.site_residents r where r.unit_id = u.id and r.role = 'kiraci')
                  or exists (select 1 from public.properties p join public.memberships mb on mb.property_id = p.id and mb.role = 'tenant' where p.site_unit_id = u.id))) x
    cross join lateral (values ('kira', public.site_unit_rent_at(x.id, coalesce(x.due, c0))), ('ortak_gider', x.aidat)) as y(kind, amt)
    where y.amt > 0 and (y.kind = 'kira' or 'ortak_gider' = any(a.modules));
    with ins as (
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, currency, fx, orig_amount, due_on, fx_estimate)
      select a.org_id, e.unit_id, cm, e.kind, '',
             case when e.kind <> 'kira' then e.base else round(e.raw * e.rate * e.mult, 2) end,
             e.currency, case when e.currency <> 'TRY' then e.rate end, case when e.currency <> 'TRY' then e.base end, e.due, e.currency <> 'TRY'
      from _auto_exp e
      where e.rate is not null
        and not exists (select 1 from public.site_auto_written w where w.unit_id = e.unit_id and w.month = cm and w.kind = e.kind)
      on conflict (unit_id, month, kind, title) do nothing
      returning unit_id, kind, amount)
    insert into _auto_ins select * from ins;
    get diagnostics k = row_count;
    n := n + k;
    -- Not yalnız yazılan kayıt için (önceki kiracının kaydı açık kaldıysa ertesi gün yeniden denenir).
    insert into public.site_auto_written (org_id, unit_id, month, kind, currency, base, mult, amount, due)
    select a.org_id, e.unit_id, cm, e.kind, e.currency, e.base, e.mult, i.amount, e.due
    from _auto_exp e join _auto_ins i on i.unit_id = e.unit_id and i.kind = e.kind
    on conflict (unit_id, month, kind) do nothing;
  end loop;

  -- 5. Dövizli kira vade günü kesinleşir (site_auto_fx_fix).
  perform public.site_auto_fx_fix(today);
  return n;
end $$;
revoke execute on function public.site_auto_run(date) from public, anon, authenticated;

-- Ticari çıkış: önceki tanımın (tahakkuk_uzlasma) aynısı; çıkış ayının kaydı gün oranına iner ve ayrılan kiracının kaydı olarak kapatılır.
create or replace function public.site_tenant_moveout(rid uuid, debt text default null, info jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.site_residents; u public.site_units; snap jsonb; pid uuid; lid uuid; res jsonb; i jsonb := coalesce(info, '{}'::jsonb);
        meth text; intr numeric; ded numeric; ref numeric; ret date; hand date; note text; cut text;
        e date; hm text; h0 date; h1 date; hdm int; part numeric; wr record; v_rent numeric; v_base numeric; v_amt numeric;
        v_rate numeric; v_est boolean; kd text; tt text; k int; prev text; tdy date := (now() at time zone 'Europe/Istanbul')::date;
begin
  select * into r from public.site_residents where id = rid for update;
  if r.id is null or not public.org_can(r.org_id, 'residents.manage') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  if r.role <> 'kiraci' then raise exception 'Çıkış yalnız kiracı kaydı için' using errcode = '22023'; end if;
  select * into u from public.site_units where id = r.unit_id for update;
  -- Kayıt önceki ayın 25'inde yazıldığından, birimin son kiracısı ayrılırken gelecek ayların önceden yazılmış, hiç ödenmemiş otomatik
  -- kira ve ortak gider kayıtları silinir (ayrılan kiracıya borç olarak kalmaz, yeni kiracıya geçmez).
  if not exists (select 1 from public.site_residents o where o.unit_id = u.id and o.role = 'kiraci' and o.id <> rid)
     and not exists (select 1 from public.properties p join public.memberships mb on mb.property_id = p.id and mb.role = 'tenant' where p.site_unit_id = u.id) then
    -- Çıkış ayı (teslim günü, yoksa bugün): otomatik yazılmış, ödenmemiş, dekontsuz ve elle değiştirilmemiş kira ve ortak gider,
    -- ayın başından (ya da sözleşme başlangıcından) teslim gününe (sözleşme daha önce bittiyse bitişe) kadarki gün oranına iner. O ayın
    -- kira ve ortak gider kaydı (ödenmiş olsa da) ayrılan kiracının kaydı olarak kapatılır (başlığa teslim günü yazılır, otomatik yazım
    -- notu silinir): aynı ay gelen yeni kiracıya kendi kıst kaydı yazılır. Teslim ayından sonraki otomatik kayıtlar (teslim günü geçmiş bir
    -- aya girildiyse bu ayınki de) silinir. Kayıt kapanışı çıkışın parçasıdır: tahakkuk yetkisinden bağımsız, sistem işlemi olarak yapılır.
    begin e := coalesce(nullif(i->>'handover_on', '')::date, tdy);
    exception when others then raise exception 'Tutar ya da tarih geçersiz' using errcode = '22023';
    end;
    hm := to_char(e, 'YYYY-MM'); h0 := date_trunc('month', e)::date;
    h1 := (h0 + interval '1 month' - interval '1 day')::date; hdm := extract(day from h1)::int;
    -- Teslim ayının kaydı henüz yazılmadıysa (25'inden önce gelecek aya teslim) o ayın kıst kirası yazılamazdı.
    if hm > to_char(tdy, 'YYYY-MM')
       and exists (select 1 from public.site_auto s join public.organizations o on o.id = s.org_id
                    where s.org_id = u.org_id and s.enabled and o.sector in ('avm', 'depo', 'gyo') and coalesce(s.last_month, '') < hm) then
      raise exception 'Teslim günü, kaydı henüz yazılmamış bir aya düşüyor. Çıkışı teslim günü ya da o ayın kaydı yazıldıktan sonra (önceki ayın 25''inden sonra) kaydet.' using errcode = '22023';
    end if;
    prev := current_setting('anahtar.system', true);
    perform set_config('anahtar.system', 'on', true);
    part := (least(e, h1, coalesce(u.lease_end, h1)) - greatest(h0, coalesce(u.lease_start, h0)) + 1)::numeric / hdm;
    if part > 0 and part < 1 then
      for wr in select aw.*, c.id as cid, c.fx as cfx, c.fx_estimate as cest from public.site_auto_written aw
                 join public.site_charges c on c.unit_id = aw.unit_id and c.month = aw.month and c.kind = aw.kind and c.title = ''
                where aw.unit_id = u.id and aw.month = hm and aw.kind in ('kira', 'ortak_gider') and aw.amount is not null
                  and c.status = 'open' and coalesce(c.paid_amount, 0) = 0 and c.receipt_path is null
                  and c.amount = aw.amount and c.due_on is not distinct from aw.due loop
        v_est := false; v_rate := 1;
        if wr.kind = 'kira' then
          v_rent := public.site_unit_rent_at(u.id, coalesce(wr.due, h0));
          continue when not (v_rent > 0);
          if wr.currency <> 'TRY' then
            -- Vadesi geldiyse vade gününden önceki kur; gelmediyse tahmini kur kalır ve vade günü kesinleşir (site_auto_fx_fix).
            v_rate := case when coalesce(wr.due, h1) <= tdy then public.fx_rate(wr.currency, coalesce(wr.due, h1) - 1) end;
            if v_rate is null then v_rate := coalesce(wr.cfx, public.fx_rate(wr.currency, tdy)); v_est := coalesce(wr.cest, false); end if;
            continue when v_rate is null;
          end if;
          v_base := round(v_rent * part, 2);
          v_amt := round(v_rent * part * v_rate * wr.mult, 2);
        else
          continue when not (u.aidat > 0);
          v_base := round(u.aidat * part, 2); v_amt := v_base;
        end if;
        update public.site_charges set amount = v_amt, fx = case when wr.currency <> 'TRY' then v_rate end,
               orig_amount = case when wr.currency <> 'TRY' then v_base end, fx_estimate = v_est
         where id = wr.cid;
      end loop;
    end if;
    foreach kd in array array['kira', 'ortak_gider'] loop
      tt := to_char(e, 'DD.MM.YYYY'); k := 1;
      while exists (select 1 from public.site_charges x where x.unit_id = u.id and x.month = hm and x.kind = kd and x.title = tt) loop
        k := k + 1; tt := to_char(e, 'DD.MM.YYYY') || ' (' || k || ')';
      end loop;
      update public.site_charges set title = tt where unit_id = u.id and month = hm and kind = kd and title = '';
    end loop;
    delete from public.site_auto_written where unit_id = u.id and month = hm and kind in ('kira', 'ortak_gider');
    delete from public.site_charges c using public.site_auto_written w
     where w.unit_id = u.id and w.month > hm and w.kind in ('kira', 'ortak_gider') and w.amount is not null
       and c.unit_id = w.unit_id and c.month = w.month and c.kind = w.kind and c.title = ''
       and c.status = 'open' and coalesce(c.paid_amount, 0) = 0 and c.receipt_path is null and c.amount = w.amount and c.due_on is not distinct from w.due;
    delete from public.site_charges c
     where c.unit_id = u.id and c.kind in ('kira', 'ortak_gider') and c.status = 'open' and coalesce(c.paid_amount, 0) = 0 and c.receipt_path is null
       and c.month > greatest(to_char(tdy, 'YYYY-MM'), hm);
    -- Otomatik yazım kaydı da silinir: aynı ay içinde yeni kiracı gelirse kaydı yeniden yazılır.
    delete from public.site_auto_written w
     where w.unit_id = u.id and w.kind in ('kira', 'ortak_gider') and w.month > hm
       and not exists (select 1 from public.site_charges c where c.unit_id = w.unit_id and c.month = w.month and c.kind = w.kind and c.title = '');
    perform set_config('anahtar.system', coalesce(prev, ''), true);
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

-- Sakin ayrılışı: önceki tanımın aynısı; borç ataması sistem işlemi (yalnız sakin yetkisi olan yönetici de ayrılışı kaydedebilir).
create or replace function public.site_resident_leave(rid uuid, debt text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.site_residents; pid uuid; ids uuid[]; prev text;
begin
  select * into r from public.site_residents where id = rid for update;
  if r.id is null or not public.org_can(r.org_id, 'residents.manage') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  select array_agg(d.id) into ids from public.site_leave_debts(rid) d;
  if coalesce(array_length(ids, 1), 0) > 0 and coalesce(debt, '') not in ('eski', 'yeni') then
    raise exception 'Ödenmemiş borç var: eski sakinde mi kalsın, yeni sakine mi geçsin? Seçim gerekli' using errcode = '22023';
  end if;
  select id into pid from public.site_periods where resident_id = rid and ended_at is null;
  -- Borcun kime kaldığı ayrılışın parçasıdır: tahakkuk yetkisinden bağımsız, sistem işlemi olarak yazılır (guard_site_charges).
  prev := current_setting('anahtar.system', true);
  perform set_config('anahtar.system', 'on', true);
  if debt = 'eski' and ids is not null then
    if pid is null then raise exception 'Sakinin açık dönemi bulunamadı' using errcode = 'P0002'; end if;
    update public.site_charges set owed_by_period = pid, updated_at = now() where id = any (ids);
  elsif debt = 'yeni' and ids is not null then
    update public.site_charges set carried = true, updated_at = now() where id = any (ids);
  end if;
  perform set_config('anahtar.system', coalesce(prev, ''), true);
  delete from public.site_residents where id = rid;
  perform public.audit('site.leave', rid::text, jsonb_build_object('unit', r.unit_id, 'role', r.role, 'debt', debt, 'charges', coalesce(array_length(ids, 1), 0)));
  return jsonb_build_object('charges', coalesce(array_length(ids, 1), 0), 'debt', debt);
end $$;
revoke execute on function public.site_resident_leave(uuid, text) from public, anon;
grant execute on function public.site_resident_leave(uuid, text) to authenticated;
