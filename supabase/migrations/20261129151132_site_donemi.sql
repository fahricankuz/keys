-- site dönemi (Aşama 1b: site, AVM, depo, GYO)
-- Sorun: aidat / kira / ciro tahakkukları, dekontlar, kira artışları, ciro bildirimleri, toplantı yanıtları ve daireye özel belgeler
-- daireye (birime) bağlı; daireye bağlı her sakin, önceki sakinler dahil, hepsini görüyordu (KVKK riski).
-- Artık daire ve birim için sakin dönemi tutulur:
--   * site_periods: sakin (malik ya da kiracı) için dönem; yönetim sakini ekleyince açılır, silince kapanır. Malik ve kiracı ayrı.
--   * Sakin yalnız kendi döneminin kayıtlarını görür. Yönetim (kurum üyeleri) bütün dönemleri görür.
--     Sınır: aynı roldeki önceki sakinin döneminin kapandığı an (dairenin ilk sakininde sınır yok: yönetim tahakkukları önce açmış olabilir).
--     Tahakkuk: sınırın ayından sonraki aylar; o ay yalnız sınırdan sonra yazıldıysa, ödenmemişse ya da kendisi ödediyse.
--     Kira artışı ve ciro bildirimi: dönem başından itibaren. Toplantı yanıtı ve daireye özel belge: dönem içinde yazılan.
--     Sitedeki dosyalar (dekont, daire belgesi) aynı kurala bağlıdır.
--   * Bir mülke kiracı olarak bağlı olup mülkü siteye bağlanmış kişi için dönem, mülkteki kiracılık dönemidir (Aşama 1a).
-- Mevcut veri: bugünkü sakinlerin dönemi "eski kayıt" olarak açılır ve sınır uygulanmaz; hiçbir sakin bugün gördüğünü kaybetmez.
-- Yeni tablo ve işlevler, politika güncellemesi; eski istemciyle uyumlu, yeniden çalıştırılabilir.

create table if not exists public.site_periods (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null references public.organizations(id) on delete cascade,
  unit_id     uuid not null references public.site_units(id) on delete cascade,
  resident_id uuid,
  user_id     uuid references public.profiles(id) on delete set null,
  role        text not null check (role in ('malik','kiraci')),
  name        text not null default '',
  started_at  timestamptz,            -- boş: bu PR öncesinden kalan dönem (sınır yok)
  ended_at    timestamptz,
  created_at  timestamptz not null default now()
);
create index if not exists site_periods_unit on public.site_periods (unit_id, role, started_at);
create index if not exists site_periods_user on public.site_periods (user_id);
create unique index if not exists site_periods_resident_open on public.site_periods (resident_id) where ended_at is null and resident_id is not null;
alter table public.site_periods enable row level security;
drop policy if exists site_periods_read on public.site_periods;
create policy site_periods_read on public.site_periods for select to authenticated
  using (public.is_org_member(org_id) or public.is_admin() or user_id = (select auth.uid()));
grant select on public.site_periods to authenticated;

/** Sakin eklenince dönem açılır; kişi koduyla bağlanınca (user_id) döneme yazılır; silinince dönem kapanır. */
create or replace function public.site_period_sync()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.site_periods (org_id, unit_id, resident_id, user_id, role, name, started_at)
    values (new.org_id, new.unit_id, new.id, new.user_id, new.role, coalesce(new.name, ''), now())
    on conflict do nothing;
    return new;
  elsif tg_op = 'UPDATE' then
    update public.site_periods set user_id = new.user_id, role = new.role, name = coalesce(new.name, ''), unit_id = new.unit_id
     where resident_id = new.id and ended_at is null;
    return new;
  else
    update public.site_periods set ended_at = now() where resident_id = old.id and ended_at is null;
    return old;
  end if;
end $$;
revoke execute on function public.site_period_sync() from public, anon, authenticated;
drop trigger if exists site_period_sync on public.site_residents;
create trigger site_period_sync after insert or update of user_id, role, unit_id, name or delete on public.site_residents
  for each row execute function public.site_period_sync();

-- Mevcut sakinler: eski kayıt dönemi (sınır yok).
insert into public.site_periods (org_id, unit_id, resident_id, user_id, role, name, started_at, created_at)
select r.org_id, r.unit_id, r.id, r.user_id, r.role, coalesce(r.name, ''), null, r.created_at
  from public.site_residents r
 where not exists (select 1 from public.site_periods p where p.resident_id = r.id and p.ended_at is null);

/** Çağıranın bu dairede görebileceği ilk an: aynı roldeki önceki sakinin döneminin kapandığı an. Önceki sakin yoksa (dairenin ilk
    sakini; yönetim tahakkukları sakinden önce açmış olabilir) sınır yoktur. '-infinity': sınır yok (yönetim, yönetici, eski kayıt
    dönemi ya da ilk sakin); 'infinity': bağlantısı yok. Mülk üzerinden bağlı kiracı için mülkteki kiracılık dönemi (Aşama 1a). */
create or replace function public.site_since(unit uuid)
returns timestamptz language plpgsql stable security definer set search_path = public as $$
declare oid uuid; s timestamptz := 'infinity'; b timestamptz; r record; pid text;
begin
  select org_id into oid from public.site_units where id = unit;
  if oid is null then return 'infinity'; end if;
  if public.is_org_member(oid) or public.is_admin() then return '-infinity'; end if;
  for r in select x.role, x.started_at from public.site_periods x where x.unit_id = unit and x.user_id = auth.uid() and x.ended_at is null loop
    if r.started_at is null then return '-infinity'; end if;
    select max(c.ended_at) into b from public.site_periods c
     where c.unit_id = unit and c.role = r.role and c.ended_at is not null and c.ended_at <= r.started_at;
    if b is null then return '-infinity'; end if;
    s := least(s, b);
  end loop;
  for pid in select p.id from public.properties p join public.memberships m on m.property_id = p.id and m.role = 'tenant'
              where p.site_unit_id = unit and m.user_id = auth.uid() loop
    s := least(s, coalesce(public.tenancy_from(pid), '-infinity'));
  end loop;
  return s;
end $$;
revoke execute on function public.site_since(uuid) from public, anon;
grant execute on function public.site_since(uuid) to authenticated;

/** An sakinin dönemine düşüyor mu. */
create or replace function public.site_at_ok(unit uuid, ts timestamptz)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(ts, now()) >= public.site_since(unit)
$$;
/** Tahakkuk sakinin dönemine düşüyor mu: dönemin başladığı aydan sonraki aylar; başladığı ay yalnız dönem içinde yazıldıysa,
    ödenmemişse ya da kendisi ödediyse (önceki sakinin o ayki ödemesi gizli kalır). */
create or replace function public.site_charge_ok(unit uuid, mon text, created timestamptz, st text, payer uuid)
returns boolean language sql stable security definer set search_path = public as $$
  with s as (select public.site_since(unit) v)
  select case when s.v = '-infinity' then true when s.v = 'infinity' then false
    else mon > to_char(s.v at time zone 'Europe/Istanbul', 'YYYY-MM')
      or (mon = to_char(s.v at time zone 'Europe/Istanbul', 'YYYY-MM')
          and (created >= s.v or payer = auth.uid() or coalesce(st, '') not in ('paid','approved','partial','review'))) end
  from s
$$;
/** Ay ("YYYY-AA") ve yazılma anıyla kayıt (ciro bildirimi) sakinin dönemine düşüyor mu. */
create or replace function public.site_month_ok(unit uuid, mon text, created timestamptz)
returns boolean language sql stable security definer set search_path = public as $$
  with s as (select public.site_since(unit) v)
  select case when s.v = '-infinity' then true when s.v = 'infinity' then false
    else mon > to_char(s.v at time zone 'Europe/Istanbul', 'YYYY-MM')
      or (mon = to_char(s.v at time zone 'Europe/Istanbul', 'YYYY-MM') and created >= s.v) end
  from s
$$;
revoke execute on function public.site_at_ok(uuid, timestamptz) from public, anon;
revoke execute on function public.site_charge_ok(uuid, text, timestamptz, text, uuid) from public, anon;
revoke execute on function public.site_month_ok(uuid, text, timestamptz) from public, anon;
grant execute on function public.site_at_ok(uuid, timestamptz), public.site_charge_ok(uuid, text, timestamptz, text, uuid),
  public.site_month_ok(uuid, text, timestamptz) to authenticated;

-- Görünürlük: sakin yalnız kendi döneminin kayıtlarını görür (yönetim değişmez).
drop policy if exists sc_read on public.site_charges;
create policy sc_read on public.site_charges for select to authenticated
  using (public.is_org_member(org_id) or public.is_admin()
         or (public.site_role(unit_id) is not null and public.site_charge_ok(unit_id, month, created_at, status, paid_by)));
drop policy if exists sc_update on public.site_charges;
create policy sc_update on public.site_charges for update to authenticated
  using (public.org_can(org_id, 'charges.manage') or public.org_can(org_id, 'payments.approve')
         or (public.site_role(unit_id) is not null and public.site_charge_ok(unit_id, month, created_at, status, paid_by)))
  with check (public.org_can(org_id, 'charges.manage') or public.org_can(org_id, 'payments.approve') or public.site_role(unit_id) is not null);

drop policy if exists src_read on public.site_rent_changes;
create policy src_read on public.site_rent_changes for select to authenticated
  using (public.is_org_member(org_id) or public.is_admin()
         or (public.site_role(unit_id) is not null and public.site_at_ok(unit_id, created_at)));

drop policy if exists st_read on public.site_turnovers;
create policy st_read on public.site_turnovers for select to authenticated
  using (public.is_org_member(org_id) or public.is_admin()
         or (public.site_role(unit_id) is not null and public.site_month_ok(unit_id, month, created_at)));

drop policy if exists smr_read on public.site_meeting_replies;
create policy smr_read on public.site_meeting_replies for select to authenticated
  using (public.is_org_member(org_id) or public.is_admin()
         or (public.site_role(unit_id) is not null and public.site_at_ok(unit_id, updated_at)));

drop policy if exists sd_read on public.site_documents;
create policy sd_read on public.site_documents for select to authenticated
  using (public.is_org_member(org_id) or public.is_admin() or uploaded_by = (select auth.uid())
         or (audience = 'herkes' and public.site_linked(org_id))
         or (audience = 'daire' and public.site_linked(org_id, unit_id) and public.site_at_ok(unit_id, created_at)));

/** Sitedeki dosya okunabilir mi: dekont ve daire belgesi sakinin dönemine bağlıdır (gerisi değişmedi). */
create or replace function public.site_file_read_ok(fname text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare folder text := split_part(coalesce(fname, ''), '/', 1); oid uuid; base text;
begin
  if auth.uid() is null or folder !~ '^site-[0-9a-f-]{36}$' or position('/' in fname) = 0 then return false; end if;
  oid := substr(folder, 6)::uuid;
  base := regexp_replace(fname, '\.k$', '');
  if public.is_org_member(oid) then return true; end if;
  if not public.is_site_resident(oid) then return false; end if;
  return exists (select 1 from public.site_documents d where d.org_id = oid and d.path in (fname, base)
                  and (d.audience = 'herkes' or (d.audience = 'daire' and public.site_linked(oid, d.unit_id) and public.site_at_ok(d.unit_id, d.created_at))))
      or exists (select 1 from public.site_charges c where c.org_id = oid and c.receipt_path in (fname, base) and public.site_role(c.unit_id) is not null
                  and public.site_charge_ok(c.unit_id, c.month, c.created_at, c.status, c.paid_by))
      or exists (select 1 from public.site_project_costs c where c.org_id = oid and c.file in (fname, base))
      or exists (select 1 from public.site_project_updates u where u.org_id = oid and (fname = any (u.photos) or base = any (u.photos)))
      or exists (select 1 from public.site_projects p where p.org_id = oid and p.cover in (fname, base) and not (p.kind <> 'proje' and p.status = 'acildi'))
      or exists (select 1 from public.site_requests r where r.org_id = oid and r.user_id = auth.uid() and (fname = any (r.media) or base = any (r.media)))
      or exists (select 1 from public.site_request_messages m join public.site_requests r on r.id = m.request_id
                  where m.org_id = oid and r.user_id = auth.uid() and (fname = any (m.media) or base = any (m.media)))
      or exists (select 1 from public.site_expenses e join public.site_cash c on c.org_id = e.org_id
                  where e.org_id = oid and e.receipt_path in (fname, base) and coalesce(c.share_summary, false) and coalesce(c.share_receipts, false));
end $$;
