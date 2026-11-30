-- borç devri (Aşama 5a: site, AVM, depo, GYO)
-- Sakin ayrılırken ödenmemiş tahakkukları için yönetim açıkça seçer (Fahri'nin kararı, PR #171: "eski sakinde kalsın ya da yeni sakine geçsin";
-- varsayılan yok, borç varsa seçim yapılmadan ayrılış kaydedilmez):
--   * 'eski': borç ayrılan sakinin dönemine bağlanır (owed_by_period). Ayrılan sakinin arşivinde görünür; yönetim ve dairenin öbür rolündeki
--     sakin (kiracı ayrılırken malik) görmeye devam eder; aynı roldeki yeni sakin görmez.
--   * 'yeni': borç dairede kalır ve aynı roldeki yeni sakin de görür (carried), dönem sınırından önce yazılmış olsa bile.
-- Ayrılan sakinin borcu sayılan tahakkuklar: dairenin ödenmemiş (open / partial / rejected) tahakkukları, sakinin dönemi içinde yazılmış ya da
-- dönemin ayından sonraki aylar; kira / ortak gider / ciro kiracının, aidat / yakıt / demirbaş / özel toplama dairenin ödeyen rolünün (site_payer).
-- Ayrılış: site_resident_leave (yetki: residents.manage); sakin silinir, dönemi kapanır (site_period_sync). Eski istemcinin doğrudan silmesi
-- çalışmaya devam eder (borç dairede kalır, bugünkü davranış).
-- Yeni sütunlar, işlevler ve politika güncellemesi; eski istemciyle uyumlu, yeniden çalıştırılabilir.

alter table public.site_charges add column if not exists owed_by_period uuid references public.site_periods(id) on delete set null;
alter table public.site_charges add column if not exists carried boolean not null default false;

/** İç işlev: ayrılan sakinin borcu sayılan ödenmemiş tahakkuklar. */
create or replace function public.site_leave_debts(rid uuid)
returns table (id uuid, month text, kind text, title text, due numeric) language sql stable security definer set search_path = public as $$
  select c.id, c.month, c.kind, c.title, c.amount - case when c.status = 'partial' then c.paid_amount else 0 end
    from public.site_residents r
    join public.site_charges c on c.unit_id = r.unit_id
    left join public.site_periods p on p.resident_id = r.id and p.ended_at is null
   where r.id = rid and c.status in ('open', 'partial', 'rejected') and c.owed_by_period is null
     and (p.started_at is null or c.created_at >= p.started_at or c.month >= to_char(p.started_at at time zone 'Europe/Istanbul', 'YYYY-MM'))
     and case when c.kind in ('kira', 'ortak_gider', 'ciro') then r.role = 'kiraci' else public.site_payer(c.unit_id) = r.role end
   order by c.month, c.kind
$$;
revoke execute on function public.site_leave_debts(uuid) from public, anon, authenticated;

/** Yönetim: ayrılıştan önce sakinin ödenmemiş borcu (seçim gerekip gerekmediği). */
create or replace function public.site_leave_preview(rid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r public.site_residents;
begin
  select * into r from public.site_residents where id = rid;
  if r.id is null or not public.org_can(r.org_id, 'residents.manage') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  return jsonb_build_object('role', r.role,
    'debts', coalesce((select jsonb_agg(jsonb_build_object('id', d.id, 'month', d.month, 'kind', d.kind, 'title', d.title, 'due', d.due)) from public.site_leave_debts(rid) d), '[]'::jsonb),
    'total', coalesce((select sum(d.due) from public.site_leave_debts(rid) d), 0));
end $$;
revoke execute on function public.site_leave_preview(uuid) from public, anon;
grant execute on function public.site_leave_preview(uuid) to authenticated;

/** Yönetim: sakinin ayrılışını kaydeder. debt: 'eski' (borç ayrılan sakinde kalır) ya da 'yeni' (yeni sakine geçer); borç varsa zorunlu. */
create or replace function public.site_resident_leave(rid uuid, debt text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.site_residents; pid uuid; ids uuid[];
begin
  select * into r from public.site_residents where id = rid for update;
  if r.id is null or not public.org_can(r.org_id, 'residents.manage') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  select array_agg(d.id) into ids from public.site_leave_debts(rid) d;
  if coalesce(array_length(ids, 1), 0) > 0 and coalesce(debt, '') not in ('eski', 'yeni') then
    raise exception 'Ödenmemiş borç var: eski sakinde mi kalsın, yeni sakine mi geçsin? Seçim gerekli' using errcode = '22023';
  end if;
  select id into pid from public.site_periods where resident_id = rid and ended_at is null;
  if debt = 'eski' and ids is not null then
    if pid is null then raise exception 'Sakinin açık dönemi bulunamadı' using errcode = 'P0002'; end if;
    update public.site_charges set owed_by_period = pid, updated_at = now() where id = any (ids);
  elsif debt = 'yeni' and ids is not null then
    update public.site_charges set carried = true, updated_at = now() where id = any (ids);
  end if;
  delete from public.site_residents where id = rid;
  perform public.audit('site.leave', rid::text, jsonb_build_object('unit', r.unit_id, 'role', r.role, 'debt', debt, 'charges', coalesce(array_length(ids, 1), 0)));
  return jsonb_build_object('charges', coalesce(array_length(ids, 1), 0), 'debt', debt);
end $$;
revoke execute on function public.site_resident_leave(uuid, text) from public, anon;
grant execute on function public.site_resident_leave(uuid, text) to authenticated;

/** Ayrılan sakinde kalan borç çağırana görünür mü: dairede aynı rolde açık dönemi olan başka sakin (yeni sakin) görmez; öbür rol ve yönetim görür. */
create or replace function public.site_owed_ok(unit uuid, owed uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select owed is null or not exists (
    select 1 from public.site_periods o join public.site_periods me on me.unit_id = o.unit_id and me.role = o.role
     where o.id = owed and me.unit_id = unit and me.user_id = auth.uid() and me.ended_at is null and me.id <> o.id)
$$;
revoke execute on function public.site_owed_ok(uuid, uuid) from public, anon;
grant execute on function public.site_owed_ok(uuid, uuid) to authenticated;

-- Görünürlük: dönem kuralı (site_charge_ok) ya da yeni sakine devredilmiş borç; ayrılan sakinde kalan borç aynı roldeki yeni sakine gizli.
drop policy if exists sc_read on public.site_charges;
create policy sc_read on public.site_charges for select to authenticated
  using (public.is_org_member(org_id) or public.is_admin()
         or (public.site_role(unit_id) is not null and (carried or public.site_charge_ok(unit_id, month, created_at, status, paid_by))
             and public.site_owed_ok(unit_id, owed_by_period)));
drop policy if exists sc_update on public.site_charges;
create policy sc_update on public.site_charges for update to authenticated
  using (public.org_can(org_id, 'charges.manage') or public.org_can(org_id, 'payments.approve')
         or (public.site_role(unit_id) is not null and (carried or public.site_charge_ok(unit_id, month, created_at, status, paid_by))
             and public.site_owed_ok(unit_id, owed_by_period)))
  with check (public.org_can(org_id, 'charges.manage') or public.org_can(org_id, 'payments.approve') or public.site_role(unit_id) is not null);
