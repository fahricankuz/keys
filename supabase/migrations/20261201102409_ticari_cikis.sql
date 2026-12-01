-- ticari çıkış ve birim sözleşme geçmişi (Aşama 5c + 5d: AVM, depo, GYO; kira ya da depozito tutulan her birim)
-- Bugün birimin kira, sözleşme tarihleri, artış, KDV/stopaj ve depozito bilgisi birim satırında duruyor; yeni kiracı gelince üzerine
-- yazılıyordu. Artık yönetim kiracıyı kaldırırken "Sözleşme bitti" derse (site_tenant_moveout) sözleşme ve depozito bilgisi site_unit_leases'e kopyalanır,
-- teslim tarihi / notu ve depozito sonucu (kira adedi ya da aynen iade; teminat mektubu ve blokede serbest bırakma) aynı kayda yazılır.
-- Sonra birimde sözleşme tarihleri ve depozito boşalır; kira, para birimi, ciro oranı, artış ve KDV/stopaj yeni kiracı için öneri olarak kalır
-- (2026-12-01 planı; Fahri "başla" dedi).
-- Görünürlük: kurum üyeleri ve yönetici tüm geçmişi görür; ayrılan kiracı yalnız kendi kaydını arşivinde (site_period_archive → lease) görür;
-- yeni kiracı eskileri görmez. Borç kararı Aşama 5a'daki gibi (site_resident_leave).
-- "Sözleşme sürüyor" derse (kayıt düzeltmesi, kişi değişikliği) eskisi gibi yalnız kişi ayrılır (site_resident_leave), birime dokunulmaz.
-- Birimde başka kiracı kaydı olsa da seçilebilir (yeni kiracı önce eklenip eskisi sonra çıkarıldığında geçmiş kaybolmasın).
-- Teminat mektubu iade edilmeden kapanan sözleşmede mektup bitiş hatırlatması geçmiş kaydından sürer (site_deposit_reminders).
-- Depozito kira adedi yönteminde girişteki kira: başlangıç (sözleşme başlangıcı, yoksa depozitonun alındığı gün, yoksa sakin dönemi) sonrası
-- ilk kira değişikliğinin eski tutarı, değişiklik yoksa güncel kira; hiç tarih yoksa bilinmez (aynen iade) (site_unit_rent_at). Hesap istemcide domain/deposit.js ile yapılır (mülkteki çıkışla aynı kural); sunucu sonucu ve yöntemi saklar.
-- Yeni tablo ve işlevler; site_leave_preview yalnız yeni bir alan ('lease') kazanır. Eski istemciyle uyumlu, yeniden çalıştırılabilir.

create table if not exists public.site_unit_leases (
  id                  uuid primary key default gen_random_uuid(),
  org_id              uuid not null references public.organizations(id) on delete cascade,
  unit_id             uuid not null references public.site_units(id) on delete cascade,
  period_id           uuid references public.site_periods(id) on delete set null,
  tenant              text not null default '' check (length(tenant) <= 120),
  rent                numeric,
  currency            text not null default 'TRY',
  turnover_rate       numeric,
  aidat               numeric,
  lease_start         date,
  lease_end           date,
  index_kind          text,
  index_rate          numeric,
  vat                 boolean not null default false,
  stopaj              boolean not null default false,
  due_day             int,
  rent_start          numeric,
  deposit_amount      numeric,
  deposit_currency    text not null default 'TRY',
  deposit_kind        text not null default 'nakit',
  deposit_on          date,
  deposit_bank        text not null default '',
  deposit_until       date,
  deposit_method      text check (deposit_method is null or deposit_method in ('oran', 'aynen')),
  deposit_interest    numeric not null default 0 check (deposit_interest >= 0),
  deposit_deducted    numeric not null default 0 check (deposit_deducted >= 0),
  deposit_refund      numeric check (deposit_refund is null or deposit_refund >= 0),
  deposit_returned_on date,
  deposit_cut_reason  text not null default '' check (length(deposit_cut_reason) <= 300),
  handover_on         date,
  handover_note       text not null default '' check (length(handover_note) <= 1000),
  ended_at            timestamptz not null default now(),
  created_by          uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at          timestamptz not null default now()
);
create index if not exists site_unit_leases_unit on public.site_unit_leases (unit_id, ended_at desc);
create index if not exists site_unit_leases_period on public.site_unit_leases (period_id);
alter table public.site_unit_leases enable row level security;
drop policy if exists not_banned on public.site_unit_leases;
create policy not_banned on public.site_unit_leases as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());
-- Yalnız okuma; yazma site_tenant_moveout ile (istemciye yazma politikası yok).
revoke insert, update, delete on public.site_unit_leases from anon, authenticated;
drop policy if exists sul_read on public.site_unit_leases;
create policy sul_read on public.site_unit_leases for select to authenticated
  using (public.is_org_member(org_id) or public.is_admin());

/** İç işlev: birimde verilen gündeki kira (o günden sonraki ilk kira değişikliğinin eski tutarı, yoksa güncel kira); gün yoksa null. */
create or replace function public.site_unit_rent_at(unit uuid, d date)
returns numeric language sql stable security definer set search_path = public as $$
  select case when d is not null then coalesce(
    (select rc.old_amount from public.site_rent_changes rc
      where rc.unit_id = unit and d is not null and rc.from_date > d and rc.old_amount is not null
      order by rc.from_date, rc.created_at limit 1),
    (select u.rent from public.site_units u where u.id = unit)) end
$$;
revoke execute on function public.site_unit_rent_at(uuid, date) from public, anon, authenticated;

/** İç işlev: ayrılan kiracı kaydıysa ve birimde sözleşme tarihi ya da depozito varsa birimin sözleşme özeti (others: birimdeki öbür kiracı kaydı); yoksa null. */
create or replace function public.site_lease_snapshot(rid uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('rent', u.rent, 'currency', u.currency, 'turnover_rate', u.turnover_rate, 'lease_start', u.lease_start, 'lease_end', u.lease_end,
           'deposit_amount', u.deposit_amount, 'deposit_currency', u.deposit_currency, 'deposit_kind', u.deposit_kind, 'deposit_on', u.deposit_on,
           'deposit_bank', u.deposit_bank, 'deposit_until', u.deposit_until, 'deposit_returned_on', u.deposit_returned_on, 'deposit_returned', u.deposit_returned,
           'deposit_cut_reason', u.deposit_cut_reason,
           'rent_start', public.site_unit_rent_at(u.id, coalesce(u.lease_start, u.deposit_on, (p.started_at at time zone 'Europe/Istanbul')::date)),
           'others', (select count(*) from public.site_residents o where o.unit_id = r.unit_id and o.role = 'kiraci' and o.id <> r.id))
    from public.site_residents r
    join public.site_units u on u.id = r.unit_id
    left join public.site_periods p on p.resident_id = r.id and p.ended_at is null
   where r.id = rid and r.role = 'kiraci'
     and (u.lease_start is not null or u.lease_end is not null or u.deposit_amount is not null)
$$;
revoke execute on function public.site_lease_snapshot(uuid) from public, anon, authenticated;

/** Yönetim: ayrılıştan önce sakinin ödenmemiş borcu ve (kiracıysa) birimin sözleşme / depozito özeti. */
create or replace function public.site_leave_preview(rid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r public.site_residents;
begin
  select * into r from public.site_residents where id = rid;
  if r.id is null or not public.org_can(r.org_id, 'residents.manage') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  return jsonb_build_object('role', r.role,
    'debts', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'month', d.month, 'kind', d.kind, 'title', d.title, 'due', d.due)) from public.site_leave_debts(rid) d), '[]'::jsonb),
    'total', coalesce((select sum(d.due) from public.site_leave_debts(rid) d), 0),
    'lease', public.site_lease_snapshot(rid));
end $$;
revoke execute on function public.site_leave_preview(uuid) from public, anon;
grant execute on function public.site_leave_preview(uuid) to authenticated;

/** Yönetim: kiracının çıkışı, sözleşme bitti. Birimde sözleşme ya da depozito varsa geçmişe yazılır (teslim ve depozito sonucuyla), birimde
    sözleşme tarihleri ve depozito boşalır; sonra ayrılış site_resident_leave ile (borç kararı debt: 'eski' / 'yeni', borç varsa zorunlu).
    info: handover_on, handover_note, deposit_method ('oran' / 'aynen'), deposit_interest, deposit_deducted, deposit_refund,
    deposit_returned_on, deposit_cut_reason. Gönderilen alan birimdeki değerin yerine geçer (boş gönderilen tarih / neden boşaltır);
    gönderilmeyen iade günü, iade tutarı ve kesinti nedeni birimde sözleşme düzenlenirken girilmiş olandan alınır. */
create or replace function public.site_tenant_moveout(rid uuid, debt text default null, info jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.site_residents; u public.site_units; snap jsonb; pid uuid; lid uuid; res jsonb; i jsonb := coalesce(info, '{}'::jsonb);
        meth text; intr numeric; ded numeric; ref numeric; ret date; hand date; note text; cut text;
begin
  select * into r from public.site_residents where id = rid for update;
  if r.id is null or not public.org_can(r.org_id, 'residents.manage') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  if r.role <> 'kiraci' then raise exception 'Çıkış yalnız kiracı kaydı için' using errcode = '22023'; end if;
  select * into u from public.site_units where id = r.unit_id for update;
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
      vat, stopaj, due_day, rent_start, deposit_amount, deposit_currency, deposit_kind, deposit_on, deposit_bank, deposit_until,
      deposit_method, deposit_interest, deposit_deducted, deposit_refund, deposit_returned_on, deposit_cut_reason, handover_on, handover_note)
  values (u.org_id, u.id, pid, r.name, u.rent, u.currency, u.turnover_rate, u.aidat, u.lease_start, u.lease_end, u.index_kind, u.index_rate,
      u.vat, u.stopaj, u.due_day, nullif(snap->>'rent_start', '')::numeric, u.deposit_amount, u.deposit_currency, u.deposit_kind, u.deposit_on, u.deposit_bank, u.deposit_until,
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

/** Sakin döneminin arşivi: o dönemdeki tahakkuklar ve dekontlar, daireye özel belgeler, (kiracıysa) sözleşme ve depozito sonucu.
    Ayrılan sakinin kendisi ya da yönetim. */
create or replace function public.site_period_archive(spid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare s public.site_periods; f timestamptz; u timestamptz;
begin
  select * into s from public.site_periods where id = spid;
  if s.id is null or not (public.is_org_member(s.org_id) or public.is_admin() or (s.user_id = auth.uid() and s.archive_deleted_at is null)) then
    raise exception 'Arşiv bulunamadı' using errcode = 'P0002';
  end if;
  select max(c.ended_at) into f from public.site_periods c where c.unit_id = s.unit_id and c.role = s.role and c.ended_at is not null
     and c.ended_at <= coalesce(s.started_at, '-infinity') and c.id <> s.id;
  f := coalesce(f, '-infinity');
  u := coalesce(s.ended_at, now());
  return jsonb_build_object(
    'period', jsonb_build_object('id', s.id, 'org', (select name from public.organizations where id = s.org_id), 'unit', public.unit_label(s.unit_id),
      'role', s.role, 'started_at', s.started_at, 'ended_at', s.ended_at,
      'delete_at', case when s.ended_at is not null then public.archive_delete_at(s.ended_at) end),
    'charges', (select coalesce(jsonb_agg(jsonb_build_object('month', c.month, 'kind', c.kind, 'title', c.title, 'amount', c.amount, 'status', c.status,
                  'paid_amount', c.paid_amount, 'paid_on', c.paid_on, 'receipt_name', c.receipt_name, 'receipt_path', c.receipt_path) order by c.month, c.kind), '[]'::jsonb)
                from public.site_charges c where c.unit_id = s.unit_id and c.created_at >= f and c.created_at <= u),
    'documents', (select coalesce(jsonb_agg(jsonb_build_object('title', d.title, 'name', d.name, 'path', d.path, 'created_at', d.created_at) order by d.created_at), '[]'::jsonb)
                  from public.site_documents d where d.unit_id = s.unit_id and d.audience = 'daire' and d.created_at >= f and d.created_at <= u),
    'lease', (select to_jsonb(l) - 'created_by' - 'org_id' from public.site_unit_leases l where l.period_id = s.id order by l.ended_at desc limit 1));
end $$;
revoke execute on function public.site_period_archive(uuid) from public, anon;
grant execute on function public.site_period_archive(uuid) to authenticated;

/** Teminat mektubu bitişine 30 ve 7 gün kala: birim yetkisi olan yöneticilere bildirim (iade edilmemiş, etkin kurum). Birimdeki mektup ve
    sözleşmesi kapanmış ama mektubu henüz iade edilmemiş geçmiş kayıtları (site_unit_leases). */
create or replace function public.site_deposit_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  insert into public.notifications (user_id, title, body, url, tag)
  select p.u, public.unit_label(x.unit_id) || ': teminat mektubu ' || (x.deposit_until - today) || ' gün sonra bitiyor',
         coalesce(nullif(x.deposit_bank, '') || ' · ', '') || 'Bitiş ' || to_char(x.deposit_until, 'DD.MM.YYYY') || '. ' ||
         case when x.closed then coalesce(nullif(x.tenant, '') || ' ayrıldı; ', '') || 'mektubu iade et ya da nakde çevir.'
              else 'Yenilenmesini ya da yerine depozito alınmasını iste.' end,
         '/uygulama/site/birimler', 'deposit-' || x.id || '-' || (x.deposit_until - today)
  from (select u.id, u.id as unit_id, u.org_id, u.deposit_bank, u.deposit_until, null::text as tenant, false as closed
          from public.site_units u
         where u.deposit_kind = 'teminat' and u.deposit_until is not null and u.deposit_returned_on is null
        union all
        select l.id, l.unit_id, l.org_id, l.deposit_bank, l.deposit_until, l.tenant, true
          from public.site_unit_leases l
         where l.deposit_kind = 'teminat' and l.deposit_until is not null and l.deposit_returned_on is null and l.deposit_amount is not null) x
  join public.organizations o on o.id = x.org_id and o.status = 'active'
  cross join lateral public.org_people(x.org_id, 'units.manage') p(u)
  where (x.deposit_until - today) in (30, 7)
  on conflict do nothing;
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_deposit_reminders(date) from public, anon, authenticated;
