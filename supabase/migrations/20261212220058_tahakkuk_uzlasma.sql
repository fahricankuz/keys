-- Otomatik tahakkukta 25'inden sonraki değişiklikler (migration tahakkuk_kist_hatirlatma'nın devamı).
--
-- Ayın kaydı önceki ayın 25'inde yazılır. Ayın 25'inden sonuna kadar ve ayın 1'inde iş her gün o ayı yeniden denetler:
--   * yeni kiracı ya da sözleşme (birim artık uygun): eksik kayıt yazılır;
--   * kira, ortak gider, aidat, sözleşme tarihleri ya da ödeme günü değişti: ödenmemiş ve yönetimin elle değiştirmediği kaydın tutarı,
--     döviz tutarı ve vadesi güncellenir;
--   * birim artık uygun değil (sözleşme o aydan önce bitti, kiracı kalmadı, aidat sıfırlandı): ödenmemiş, elle değiştirilmemiş kayıt silinir.
-- Yönetimin sildiği kayıt yeniden yazılmaz; elle değiştirilen ya da ödemesi/dekontu gelen kayda dokunulmaz.
-- Bunun için iş yazdığını site_auto_written'a not eder (yalnız sunucu işlevleri kullanır; istemciye kapalı).
-- Yalnız tablo ekler ve işlevleri yeniler: eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.site_auto_written (
  org_id uuid not null references public.organizations(id) on delete cascade,
  unit_id uuid not null references public.site_units(id) on delete cascade,
  month text not null,
  kind text not null,
  currency text,
  base numeric,          -- döviz cinsinden ya da TL tutar (kıst ise gün oranlı), KDV/stopaj ve kur öncesi
  mult numeric,          -- KDV (1,2), stopaj (0,8) ya da 1
  amount numeric,        -- işin yazdığı TL tutar; boşsa kayıt elle girilmişti, iş dokunmaz
  due date,
  created_at timestamptz not null default now(),
  primary key (unit_id, month, kind)
);
alter table public.site_auto_written enable row level security;
revoke all on public.site_auto_written from public, anon, authenticated;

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
      cross join lateral (values ('kira', x.rent), ('ortak_gider', x.aidat)) as y(kind, amt)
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

-- Ticari çıkış: önceki tanımın aynısı; gelecek ayın silinen kaydının otomatik yazım notu da silinir.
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
  if not exists (select 1 from public.site_residents o where o.unit_id = u.id and o.role = 'kiraci' and o.id <> rid)
     and not exists (select 1 from public.properties p join public.memberships mb on mb.property_id = p.id and mb.role = 'tenant' where p.site_unit_id = u.id) then
    delete from public.site_charges c
     where c.unit_id = u.id and c.kind in ('kira', 'ortak_gider') and c.status = 'open' and coalesce(c.paid_amount, 0) = 0 and c.receipt_path is null
       and c.month > to_char((now() at time zone 'Europe/Istanbul')::date, 'YYYY-MM');
    -- Otomatik yazım kaydı da silinir: aynı ay içinde yeni kiracı gelirse kaydı yeniden yazılır.
    delete from public.site_auto_written w
     where w.unit_id = u.id and w.kind in ('kira', 'ortak_gider') and w.month > to_char((now() at time zone 'Europe/Istanbul')::date, 'YYYY-MM')
       and not exists (select 1 from public.site_charges c where c.unit_id = w.unit_id and c.month = w.month and c.kind = w.kind and c.title = '');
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
