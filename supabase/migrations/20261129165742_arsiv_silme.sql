-- arşiv silme (Aşama 2b: 1 yıllık uyarı ve silme)
-- Kapanan kiracılık / sakin döneminin arşivi kapanıştan 1 yıl + 30 gün sonra silinir:
--   * 1. yıl dolunca "30 gün sonra silinecek, indirin" uyarısı; 23 gün sonra "7 gün sonra silinecek" hatırlatması. Bildirim olarak gider;
--     etiket "acct-arsiv-…" olduğu için push fonksiyonu e-postasını da gönderir (işlem e-postası: e-posta bildirimlerini kapatanlara da gider).
--     Alıcılar: mülkte eski kiracılar ve mülk sahibi; sitede eski sakin ve kurumun master yöneticisi. Her uyarı her kişiye bir kez.
--   * 30. gün: döneme ait belgeler silinir; depodaki dosyalar (dekont görselleri, belge dosyaları, mesaj ekleri, tutanak fotoğrafları)
--     storage_purge kuyruğuna alınır ve mail-send'in 15 dakikalık süpürmesinde Storage API ile kaldırılır; tutanak ve oda fotoğrafları
--     dönemden çıkarılır; eski kiracının arşiv erişimi kalkar (archive_deleted_at). Ödeme kayıtları (tutar, ay, tarih) vergi için kalır.
--   * İşlem kaydı: audit('archive.delete').
-- archive_daily günlük çalışır (cron anahtar-arsiv, 05:00 UTC). Yeni tablolar ve işlevler; eski istemciyle uyumlu, yeniden çalıştırılabilir.

create table if not exists public.archive_notices (
  kind       text not null check (kind in ('tenancy','site')),
  ref        uuid not null,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  stage      text not null check (stage in ('warn','remind')),
  created_at timestamptz not null default now(),
  primary key (kind, ref, user_id, stage)
);
alter table public.archive_notices enable row level security;
revoke all on public.archive_notices from anon, authenticated;

create table if not exists public.storage_purge (
  path       text primary key,
  bucket     text not null default 'evim',
  reason     text not null default '',
  created_at timestamptz not null default now(),
  tries      int not null default 0
);
alter table public.storage_purge enable row level security;
revoke all on public.storage_purge from anon, authenticated;

/** İç işlev: depodaki dosyayı silme kuyruğuna alır (küçük kopya ".k" de). */
create or replace function public.purge_file(pth text, why text)
returns void language sql security definer set search_path = public as $$
  insert into public.storage_purge (path, reason) select x, why from unnest(array[pth, pth || '.k']) x where pth is not null and pth <> ''
  on conflict (path) do nothing
$$;
revoke execute on function public.purge_file(text, text) from public, anon, authenticated;

/** mail-send (service role): silinecek dosyalardan bir grup alır; deneme sayısı artar (5 denemeden sonra bırakılır). */
create or replace function public.storage_purge_take(lim int default 100)
returns table (path text, bucket text) language sql security definer set search_path = public as $$
  update public.storage_purge s set tries = s.tries + 1
   where s.path in (select x.path from public.storage_purge x where x.tries < 5 order by x.created_at limit greatest(1, least(lim, 1000)))
  returning s.path, s.bucket
$$;
/** mail-send: silinen dosyaları kuyruktan çıkarır. */
create or replace function public.storage_purge_done(paths text[])
returns int language sql security definer set search_path = public as $$
  with d as (delete from public.storage_purge where path = any (paths) returning 1) select count(*)::int from d
$$;
revoke execute on function public.storage_purge_take(int) from public, anon, authenticated;
revoke execute on function public.storage_purge_done(text[]) from public, anon, authenticated;

/** İç işlev: kapanmış kiracılığın arşivini siler (belgeler, dosyalar, tutanak fotoğrafları); ödeme kayıtları kalır. */
create or replace function public.tenancy_archive_delete(tid uuid)
returns void language plpgsql security definer set search_path = public as $$
declare t public.tenancies; f timestamptz; u timestamptz; r record;
begin
  select * into t from public.tenancies where id = tid for update;
  if t.id is null or t.status <> 'closed' or t.archive_deleted_at is not null then return; end if;
  select max(c.closed_at) into f from public.tenancies c where c.property_id = t.property_id and c.status = 'closed' and c.closed_at < t.closed_at and c.id <> t.id;
  f := greatest(t.started_on::timestamp at time zone 'Europe/Istanbul', coalesce(f, '-infinity'));
  u := t.closed_at;
  -- Döneme ait belgeler ve dosyaları.
  for r in select d.id, d.path from public.documents d where d.tenancy_id = t.id loop
    perform public.purge_file(r.path, 'arsiv');
  end loop;
  delete from public.documents where tenancy_id = t.id;
  -- Dönem içindeki dekont görselleri ve mesaj ekleri: kayıt kalır, dosya silinir.
  for r in select y.receipt_path p from public.payments y where y.property_id = t.property_id and y.receipt_path is not null
             and y.updated_at >= f and y.updated_at <= u loop
    perform public.purge_file(r.p, 'arsiv');
  end loop;
  update public.payments set receipt_path = null where property_id = t.property_id and receipt_path is not null and updated_at >= f and updated_at <= u;
  for r in select m.image_path p from public.messages m where m.property_id = t.property_id and m.image_path is not null and m.at >= f and m.at <= u loop
    perform public.purge_file(r.p, 'arsiv');
  end loop;
  update public.messages set image_path = null where property_id = t.property_id and image_path is not null and at >= f and at <= u;
  -- Mülk klasöründe dönem içinde yüklenen diğer dosyalar (tutanak, talep fotoğrafları): mülke ait bir belgenin dosyası değilse.
  for r in select o.name from storage.objects o
            where o.bucket_id = 'evim' and (storage.foldername(o.name))[1] = t.property_id and o.created_at >= f and o.created_at <= u
              and not exists (select 1 from public.documents d where d.property_id = t.property_id and d.path in (o.name, regexp_replace(o.name, '\.k$', ''))) loop
    insert into public.storage_purge (path, reason) values (r.name, 'arsiv') on conflict (path) do nothing;
  end loop;
  update public.tenancies set inspect = null, move_out = case when move_out is null then null else move_out - 'rooms' end, archive_deleted_at = now() where id = t.id;
  perform public.audit('archive.delete', t.id::text, jsonb_build_object('kind', 'tenancy', 'property', t.property_id));
end $$;
revoke execute on function public.tenancy_archive_delete(uuid) from public, anon, authenticated;

/** İç işlev: kapanmış sakin döneminin arşivini siler (daire belgeleri ve dekont dosyaları); tahakkuk kayıtları kalır. */
create or replace function public.site_period_archive_delete(spid uuid)
returns void language plpgsql security definer set search_path = public as $$
declare s public.site_periods; f timestamptz; r record;
begin
  select * into s from public.site_periods where id = spid for update;
  if s.id is null or s.ended_at is null or s.archive_deleted_at is not null then return; end if;
  select max(c.ended_at) into f from public.site_periods c where c.unit_id = s.unit_id and c.role = s.role and c.ended_at is not null
     and c.ended_at <= coalesce(s.started_at, '-infinity') and c.id <> s.id;
  f := coalesce(f, '-infinity');
  for r in select d.id, d.path from public.site_documents d where d.unit_id = s.unit_id and d.audience = 'daire' and d.created_at >= f and d.created_at <= s.ended_at loop
    perform public.purge_file(r.path, 'arsiv');
  end loop;
  delete from public.site_documents where unit_id = s.unit_id and audience = 'daire' and created_at >= f and created_at <= s.ended_at;
  for r in select c.receipt_path p from public.site_charges c where c.unit_id = s.unit_id and c.receipt_path is not null and c.created_at >= f and c.created_at <= s.ended_at
             and (c.paid_by = s.user_id or c.paid_by is null) loop
    perform public.purge_file(r.p, 'arsiv');
  end loop;
  update public.site_charges set receipt_path = null where unit_id = s.unit_id and receipt_path is not null and created_at >= f and created_at <= s.ended_at
     and (paid_by = s.user_id or paid_by is null);
  update public.site_periods set archive_deleted_at = now() where id = s.id;
  perform public.audit('archive.delete', s.id::text, jsonb_build_object('kind', 'site', 'unit', s.unit_id));
end $$;
revoke execute on function public.site_period_archive_delete(uuid) from public, anon, authenticated;

/** Günlük iş: 1 yıl dolan arşivler için uyarı, 23 gün sonra hatırlatma, 30. gün silme. at: test için "şimdi". Döner: {warned, reminded, deleted}. */
create or replace function public.archive_daily(at timestamptz default now())
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; w int := 0; m int := 0; d int := 0; n int;
begin
  -- Mülk kiracılıkları: alıcılar eski kiracılar ve mülk sahibi.
  for r in
    select t.id, t.property_id, t.closed_at, p.name pname, x.uid, x.is_owner,
           case when at >= t.closed_at + interval '1 year' + interval '23 days' then 'remind' else 'warn' end as stage
      from public.tenancies t join public.properties p on p.id = t.property_id
      cross join lateral (select m.user_id uid, false is_owner from public.tenancy_members m where m.tenancy_id = t.id
                          union select p.owner_id, true) x
     where t.status = 'closed' and t.archive_deleted_at is null and t.closed_at is not null
       and at >= t.closed_at + interval '1 year' and at < public.archive_delete_at(t.closed_at)
  loop
    insert into public.archive_notices (kind, ref, user_id, stage) values ('tenancy', r.id, r.uid, r.stage) on conflict do nothing;
    get diagnostics n = row_count;
    if n = 0 then continue; end if;
    insert into public.notifications (user_id, title, body, url, tag)
    values (r.uid,
            case r.stage when 'warn' then 'Arşiv 30 gün sonra silinecek' else 'Arşiv 7 gün sonra silinecek' end,
            r.pname || ' mülküne ait ' || case when r.is_owner then 'önceki kiracılık' else 'kiracılık' end || ' belgeleriniz 1 yıl geçtiği için '
              || to_char(public.archive_delete_at(r.closed_at) at time zone 'Europe/Istanbul', 'DD.MM.YYYY') || ' tarihinde silinecek. Tutmak istiyorsanız arşivi indirin.',
            '/uygulama/arsiv?t=' || r.id, 'acct-arsiv-' || r.stage || '-' || r.id)
    on conflict do nothing;
    if r.stage = 'warn' then w := w + 1; else m := m + 1; end if;
  end loop;
  -- Site / AVM / depo dönemleri: alıcılar eski sakin ve kurumun master yöneticisi.
  for r in
    select s.id, s.ended_at, o.name oname, public.unit_label(s.unit_id) unit, x.uid, x.is_mgr,
           case when at >= s.ended_at + interval '1 year' + interval '23 days' then 'remind' else 'warn' end as stage
      from public.site_periods s join public.organizations o on o.id = s.org_id
      cross join lateral (select s.user_id uid, false is_mgr where s.user_id is not null
                          union select om.user_id, true from public.org_members om where om.org_id = s.org_id and om.is_master) x
     where s.ended_at is not null and s.archive_deleted_at is null
       and at >= s.ended_at + interval '1 year' and at < public.archive_delete_at(s.ended_at)
  loop
    insert into public.archive_notices (kind, ref, user_id, stage) values ('site', r.id, r.uid, r.stage) on conflict do nothing;
    get diagnostics n = row_count;
    if n = 0 then continue; end if;
    insert into public.notifications (user_id, title, body, url, tag)
    values (r.uid,
            case r.stage when 'warn' then 'Arşiv 30 gün sonra silinecek' else 'Arşiv 7 gün sonra silinecek' end,
            r.oname || ' · ' || r.unit || ' için ' || case when r.is_mgr then 'ayrılan sakinin dönemine ait' else 'size ait' end || ' belgeler 1 yıl geçtiği için '
              || to_char(public.archive_delete_at(r.ended_at) at time zone 'Europe/Istanbul', 'DD.MM.YYYY') || ' tarihinde silinecek. Tutmak istiyorsanız arşivi indirin.',
            '/uygulama/arsiv?s=' || r.id, 'acct-arsiv-' || r.stage || '-' || r.id)
    on conflict do nothing;
    if r.stage = 'warn' then w := w + 1; else m := m + 1; end if;
  end loop;
  -- Silme.
  for r in select id from public.tenancies where status = 'closed' and archive_deleted_at is null and closed_at is not null and at >= public.archive_delete_at(closed_at) loop
    perform public.tenancy_archive_delete(r.id); d := d + 1;
  end loop;
  for r in select id from public.site_periods where ended_at is not null and archive_deleted_at is null and at >= public.archive_delete_at(ended_at) loop
    perform public.site_period_archive_delete(r.id); d := d + 1;
  end loop;
  return jsonb_build_object('warned', w, 'reminded', m, 'deleted', d);
end $$;
revoke execute on function public.archive_daily(timestamptz) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-arsiv';
    perform cron.schedule('anahtar-arsiv', '0 5 * * *', 'select public.archive_daily()');
  end if;
end $$;
