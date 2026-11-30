-- malik değişimi (Aşama 5b: daire / birim satışı)
-- Yönetim "Malik değişti" der (yetki: residents.manage). Fahri'nin kararları (devir notu ve PR #171):
--   * eski malikin dönemi kapanır (sakin kaydı kalkar, site_period_sync); ödenmemiş borcu için borç devri sorulur ('eski' / 'yeni',
--     Aşama 5a ile aynı kural, borç varsa seçim zorunlu);
--   * eski malikin siteye bağlı mülkünün bağlantısı (properties.site_unit_id) çözülür; mülkün kendisine dokunulmaz;
--   * yeni malik kaydı açılır (davet kodu ile bağlanır); yeni malik eski ayları görmez, bu ayın ödenmemiş tahakkukunu görür (site dönemi);
--   * dairedeki kiracının dönemi etkilenmez.
-- Yeni işlev; eski istemciyle uyumlu, yeniden çalıştırılabilir.

/** Yönetim: dairenin malikini değiştirir. Döner: { new_id, charges, unlinked }. */
create or replace function public.site_owner_change(rid uuid, debt text default null, new_name text default '', new_phone text default '', new_email text default '')
returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.site_residents; res jsonb; nid uuid; un int;
begin
  select * into r from public.site_residents where id = rid;
  if r.id is null or not public.org_can(r.org_id, 'residents.manage') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  if r.role <> 'malik' then raise exception 'Yalnız malik kaydı için' using errcode = '22023'; end if;
  if length(btrim(coalesce(new_name, ''))) = 0 then raise exception 'Yeni malikin adı gerekli' using errcode = '22023'; end if;
  -- Önce ayrılış ve borç kararı (ödeyen rol hesabı bağlantı çözülmeden yapılır).
  res := public.site_resident_leave(rid, debt);
  -- Eski malikin siteye bağlı mülkü: bağlantı çözülür (o mülkün kiracısının site bağlantısı da düşer).
  with u as (update public.properties set site_unit_id = null, updated_at = now()
              where site_unit_id = r.unit_id and r.user_id is not null and owner_id = r.user_id returning 1)
  select count(*) into un from u;
  insert into public.site_residents (org_id, unit_id, role, name, phone, email)
  values (r.org_id, r.unit_id, 'malik', btrim(new_name), btrim(coalesce(new_phone, '')), lower(btrim(coalesce(new_email, ''))))
  returning id into nid;
  perform public.audit('site.owner_change', r.unit_id::text, jsonb_build_object('old', rid, 'new', nid, 'debt', debt, 'unlinked', un));
  return jsonb_build_object('new_id', nid, 'charges', res -> 'charges', 'unlinked', un);
end $$;
revoke execute on function public.site_owner_change(uuid, text, text, text, text) from public, anon;
grant execute on function public.site_owner_change(uuid, text, text, text, text) to authenticated;
