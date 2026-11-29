-- dönemi kapat (Aşama 2a: çıkışın sonu ve arşiv)
-- * tenancy_close: mülk sahibi (ya da karar yetkili ekip) "Kiracılığı bitir" der. Dönem çıkış tarihiyle kapanır; giriş tutanağı, çıkış
--   süreci (kesintiler, iade) ve yenileme döneme taşınır; mülk yeni kiracı için temizlenir (tutanak, çıkış, yenileme, depozito);
--   kiracıların mülk bağlantısı ve bekleyen kiracı davetleri kalkar. Kira tutarı yeni kiracıya öneri olarak kalır.
-- * Arşiv: eski kiracı kendi döneminin kayıtlarını salt okunur görür (my_past_tenancies, tenancy_archive); mülk sahibi ve ekibi bütün
--   kapalı dönemleri görür (property_tenancies, tenancy_archive). Eski kiracı arşivdeki dosyaları okuyabilir (evim_read).
-- * Site / AVM / depo / GYO: ayrılan sakin kendi döneminin tahakkuk, dekont ve daire belgelerini salt okunur görür
--   (my_past_site_periods, site_period_archive); dosyaları site_file_read_ok ile okunur.
-- * archived_until: arşivin silineceği tarih (kapanıştan 1 yıl + 30 gün; uyarı ve silme Aşama 2b).
-- Yeni sütunlar ve işlevler; eski istemciyle uyumlu, yeniden çalıştırılabilir.

alter table public.tenancies add column if not exists inspect jsonb;
alter table public.tenancies add column if not exists move_out jsonb;
alter table public.tenancies add column if not exists renewal jsonb;
alter table public.tenancies add column if not exists deposit_note text;
alter table public.tenancies add column if not exists closed_by uuid references public.profiles(id) on delete set null;
alter table public.tenancies add column if not exists archive_deleted_at timestamptz;
alter table public.site_periods add column if not exists archive_deleted_at timestamptz;

/** Arşivin silineceği an: kapanıştan 1 yıl + 30 gün (uyarı 1 yılda gider). */
create or replace function public.archive_delete_at(closed timestamptz)
returns timestamptz language sql immutable set search_path = public as $$ select closed + interval '1 year' + interval '30 days' $$;

/** Mülk sahibi / karar yetkili ekip: kiracılığı bitirir. ended: çıkış tarihi (yoksa çıkış sürecindeki tarih, o da yoksa bugün). */
create or replace function public.tenancy_close(pid text, ended date default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare t public.tenancies; sh public.property_shared; p public.properties; e date; today date := (now() at time zone 'Europe/Istanbul')::date;
begin
  if not public.member_can(pid, 'decide') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  select * into t from public.tenancies where property_id = pid and status = 'open' for update;
  if t.id is null then raise exception 'Bu mülkte açık kiracılık yok' using errcode = '22023'; end if;
  select * into sh from public.property_shared where property_id = pid;
  select * into p from public.properties where id = pid;
  e := coalesce(ended, nullif(sh.move_out ->> 'date', '')::date, today);
  if e < t.started_on then e := t.started_on; end if;
  insert into public.messages (id, property_id, from_role, by_user, body)
  values (gen_random_uuid()::text, pid, 'system', null, 'Kiracılık sona erdi · ' || to_char(e, 'DD.MM.YYYY'));
  update public.tenancies set status = 'closed', ended_on = e, closed_at = now(), closed_by = auth.uid(),
         inspect = sh.inspect, move_out = sh.move_out, renewal = sh.renewal,
         deposit_start = coalesce(nullif(p.deposit, 0), deposit_start), deposit_note = p.deposit_note
   where id = t.id;
  update public.tenancy_members set left_at = coalesce(left_at, now()) where tenancy_id = t.id;
  -- Mülk yeni kiracı için temizlenir. Ortak alan satırı yeniden açılır: kilitli tutanak güncellemeyle değiştirilemez (guard_shared),
  -- kilit yalnız o dönem içindir ve tutanak artık dönemde saklanıyor.
  delete from public.property_shared where property_id = pid;
  insert into public.property_shared (property_id) values (pid) on conflict (property_id) do nothing;
  update public.properties set deposit = 0, deposit_note = '', updated_at = now() where id = pid;
  delete from public.memberships where property_id = pid and role = 'tenant';
  delete from public.invites where property_id = pid and role = 'tenant' and accepted_by is null;
  perform public.log_activity(pid, 'tenancy', 'close', t.id::text, jsonb_build_object('ended', e), auth.uid());
  return t.id;
end $$;
revoke execute on function public.tenancy_close(text, date) from public, anon;
grant execute on function public.tenancy_close(text, date) to authenticated;

/** Dönemi görebilir mi: mülk sahibi / ekip ya da dönemin kiracısı (arşiv silinmemişse). */
create or replace function public.tenancy_can_read(tid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.tenancies t where t.id = tid
                 and (public.member_role(t.property_id) in ('landlord','agent','accountant','staff') or public.is_admin()
                      or (t.archive_deleted_at is null and exists (select 1 from public.tenancy_members m where m.tenancy_id = t.id and m.user_id = auth.uid()))))
$$;
revoke execute on function public.tenancy_can_read(uuid) from public, anon;
grant execute on function public.tenancy_can_read(uuid) to authenticated;

/** Eski kiracı: kapanmış kiracılıklarım (arşiv silinmemiş). */
create or replace function public.my_past_tenancies()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'property_id', t.property_id, 'property', p.name, 'addr', p.addr,
           'landlord', public.short_name(o.name), 'started_on', t.started_on, 'ended_on', t.ended_on, 'closed_at', t.closed_at,
           'delete_at', public.archive_delete_at(t.closed_at)) order by t.ended_on desc), '[]'::jsonb)
  from public.tenancies t join public.tenancy_members m on m.tenancy_id = t.id and m.user_id = auth.uid()
  join public.properties p on p.id = t.property_id left join public.profiles o on o.id = p.owner_id
  where t.status = 'closed' and t.archive_deleted_at is null
$$;
revoke execute on function public.my_past_tenancies() from public, anon;
grant execute on function public.my_past_tenancies() to authenticated;

/** Mülk sahibi / ekip: mülkün kapanmış dönemleri (kiracı adlarıyla). */
create or replace function public.property_tenancies(pid text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if coalesce(public.member_role(pid), '') not in ('landlord','agent','accountant','staff') and not public.is_admin() then
    raise exception 'Bu işlem için yetkin yok' using errcode = '42501';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'started_on', t.started_on, 'ended_on', t.ended_on, 'closed_at', t.closed_at,
           'delete_at', public.archive_delete_at(t.closed_at), 'archive_deleted', t.archive_deleted_at is not null,
           'tenants', (select coalesce(jsonb_agg(coalesce(nullif(pr.name, ''), 'Kiracı') order by m.joined_at), '[]'::jsonb)
                        from public.tenancy_members m join public.profiles pr on pr.id = m.user_id where m.tenancy_id = t.id))
         order by t.ended_on desc) from public.tenancies t where t.property_id = pid and t.status = 'closed'), '[]'::jsonb);
end $$;
revoke execute on function public.property_tenancies(text) from public, anon;
grant execute on function public.property_tenancies(text) to authenticated;

/** Dönemin arşivi (salt okunur): ödemeler, mesajlar, talepler, belgeler, tutanak, çıkış ve depozito. Mülk sahibi / ekip ya da dönemin kiracısı. */
create or replace function public.tenancy_archive(tid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t public.tenancies; p public.properties; f timestamptz; u timestamptz; fm text; um text; prev date;
begin
  select * into t from public.tenancies where id = tid;
  if t.id is null or not public.tenancy_can_read(tid) then raise exception 'Arşiv bulunamadı' using errcode = 'P0002'; end if;
  select * into p from public.properties where id = t.property_id;
  select max(c.closed_at) into f from public.tenancies c where c.property_id = t.property_id and c.status = 'closed' and c.closed_at < coalesce(t.closed_at, now()) and c.id <> t.id;
  f := greatest(t.started_on::timestamp at time zone 'Europe/Istanbul', coalesce(f, '-infinity'));
  u := coalesce(t.closed_at, now());
  select max(c.ended_on) into prev from public.tenancies c where c.property_id = t.property_id and c.status = 'closed' and c.ended_on < t.started_on;
  fm := greatest(to_char(t.started_on, 'YYYY-MM'), coalesce(to_char(prev + 1, 'YYYY-MM'), ''));
  um := to_char(coalesce(t.ended_on, (now() at time zone 'Europe/Istanbul')::date), 'YYYY-MM');
  return jsonb_build_object(
    'tenancy', jsonb_build_object('id', t.id, 'property_id', t.property_id, 'property', p.name, 'addr', p.addr, 'started_on', t.started_on,
      'ended_on', t.ended_on, 'status', t.status, 'rent_start', t.rent_start, 'deposit', t.deposit_start, 'deposit_note', t.deposit_note,
      'delete_at', case when t.closed_at is not null then public.archive_delete_at(t.closed_at) end, 'archive_deleted', t.archive_deleted_at is not null),
    'payments', (select coalesce(jsonb_agg(jsonb_build_object('month', y.month, 'kind', y.kind, 'status', y.status, 'amount', y.amount, 'paid_on', y.paid_on,
                   'method', y.method, 'receipt_name', y.receipt_name, 'receipt_path', y.receipt_path) order by y.month, y.kind), '[]'::jsonb)
                 from public.payments y where y.property_id = t.property_id and y.month between fm and um),
    'messages', (select coalesce(jsonb_agg(jsonb_build_object('at', m.at, 'from_role', m.from_role, 'body', m.body, 'image_path', m.image_path) order by m.at), '[]'::jsonb)
                 from public.messages m where m.property_id = t.property_id and m.at >= f and m.at <= u),
    'requests', (select coalesce(jsonb_agg(jsonb_build_object('title', r.title, 'cat', r.cat, 'status', r.status, 'req_date', r.req_date, 'cost', r.cost) order by r.created_at), '[]'::jsonb)
                 from public.requests r where r.property_id = t.property_id and r.created_at >= f and r.created_at <= u),
    'documents', (select coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'cat', d.cat, 'name', d.name, 'path', d.path, 'uploaded_on', d.uploaded_on) order by d.uploaded_on), '[]'::jsonb)
                  from public.documents d where d.tenancy_id = t.id),
    'inspect', t.inspect, 'move_out', t.move_out);
end $$;
revoke execute on function public.tenancy_archive(uuid) from public, anon;
grant execute on function public.tenancy_archive(uuid) to authenticated;

/** Depodaki dosya eski kiracının arşivinde mi (dönemi içinde yüklenmiş ya da dönemin belgesi; arşiv silinmemiş). */
create or replace function public.archive_file_ok(pid text, pth text, created timestamptz)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.tenancies t join public.tenancy_members m on m.tenancy_id = t.id and m.user_id = auth.uid()
     where t.property_id = pid and t.status = 'closed' and t.archive_deleted_at is null
       and ((created >= t.started_on::timestamp at time zone 'Europe/Istanbul' and created <= t.closed_at)
            or exists (select 1 from public.documents d where d.tenancy_id = t.id and d.path in (pth, regexp_replace(pth, '\.k$', '')))))
$$;
revoke execute on function public.archive_file_ok(text, text, timestamptz) from public, anon;
grant execute on function public.archive_file_ok(text, text, timestamptz) to authenticated;

drop policy if exists evim_read on storage.objects;
create policy evim_read on storage.objects for select to authenticated
  using (bucket_id = 'evim' and (public.is_admin() or owner = (select auth.uid())
    or ((storage.foldername(name))[1] !~* '^(site|hukuk)-'
        and ((public.is_member((storage.foldername(name))[1])
              and public.file_review_ok(storage.objects.name)
              and public.tenancy_file_ok((storage.foldername(name))[1], storage.objects.name, storage.objects.created_at))
             or public.archive_file_ok((storage.foldername(name))[1], storage.objects.name, storage.objects.created_at)))));

-- ---- Site / AVM / depo / GYO: ayrılan sakinin arşivi -----------------------------------------------------------------------

/** Ayrılan sakin: kapanmış dönemlerim (arşiv silinmemiş). */
create or replace function public.my_past_site_periods()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'org', o.name, 'sector', o.sector, 'unit', public.unit_label(s.unit_id), 'role', s.role,
           'started_at', s.started_at, 'ended_at', s.ended_at, 'delete_at', public.archive_delete_at(s.ended_at)) order by s.ended_at desc), '[]'::jsonb)
  from public.site_periods s join public.organizations o on o.id = s.org_id
  where s.user_id = auth.uid() and s.ended_at is not null and s.archive_deleted_at is null
$$;
revoke execute on function public.my_past_site_periods() from public, anon;
grant execute on function public.my_past_site_periods() to authenticated;

/** Sakin döneminin arşivi: o dönemdeki tahakkuklar ve dekontlar, daireye özel belgeler. Ayrılan sakinin kendisi ya da yönetim. */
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
                  from public.site_documents d where d.unit_id = s.unit_id and d.audience = 'daire' and d.created_at >= f and d.created_at <= u));
end $$;
revoke execute on function public.site_period_archive(uuid) from public, anon;
grant execute on function public.site_period_archive(uuid) to authenticated;

/** Sitedeki dosya ayrılan sakinin arşivinde mi (o dönemin dekontu ya da daire belgesi). */
create or replace function public.site_archive_file_ok(fname text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.site_periods s
     where s.user_id = auth.uid() and s.ended_at is not null and s.archive_deleted_at is null
       and ((exists (select 1 from public.site_charges c where c.unit_id = s.unit_id and c.receipt_path in (fname, regexp_replace(fname, '\.k$', ''))
                     and c.created_at <= s.ended_at and (c.paid_by = auth.uid() or c.created_at >= coalesce(s.started_at, '-infinity'))))
            or exists (select 1 from public.site_documents d where d.unit_id = s.unit_id and d.audience = 'daire' and d.path in (fname, regexp_replace(fname, '\.k$', ''))
                       and d.created_at <= s.ended_at and d.created_at >= coalesce(s.started_at, '-infinity'))))
$$;
revoke execute on function public.site_archive_file_ok(text) from public, anon;
grant execute on function public.site_archive_file_ok(text) to authenticated;

drop policy if exists site_files_read on storage.objects;
create policy site_files_read on storage.objects for select to authenticated
  using (bucket_id = 'evim' and (public.site_file_read_ok(name) or public.site_archive_file_ok(name)));
