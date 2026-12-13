-- crm sablonlar: kişiye göre hazır WhatsApp / e-posta metni ve hizmete göre video-sunum dosyaları (yalnız yönetici).
-- Yeniden çalıştırılabilir. Eski istemciyle de çalışır: yalnız yeni tablo ve kova eklenir, mevcut hiçbir şey değişmez.
-- Hazır metinler uygulamada yerleşiktir; crm_templates yalnız yöneticinin değiştirdiği metni tutar (kayıt yoksa yerleşik metin kullanılır).

-- ---------------------------------------------------------------------
-- 1. crm_templates: kitle (segment) başına bir kayıt
-- ---------------------------------------------------------------------
create table if not exists public.crm_templates (
  segment      text primary key check (segment in ('genel', 'bireysel', 'site', 'avm', 'gyo', 'depo', 'emlak', 'family', 'diger')),
  wa_text      text not null default '' check (length(wa_text) <= 2000),
  mail_subject text not null default '' check (length(mail_subject) <= 200),
  mail_body    text not null default '' check (length(mail_body) <= 6000),
  updated_at   timestamptz not null default now(),
  updated_by   uuid references auth.users(id) on delete set null
);
alter table public.crm_templates enable row level security;
drop policy if exists crmt_admin on public.crm_templates;
create policy crmt_admin on public.crm_templates for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select, insert, update, delete on public.crm_templates to authenticated;

-- ---------------------------------------------------------------------
-- 2. crm_assets: kitleye bağlı video ve sunum dosyaları (kitle başına en çok 6)
-- ---------------------------------------------------------------------
create table if not exists public.crm_assets (
  id         uuid primary key default gen_random_uuid(),
  segment    text not null check (segment in ('genel', 'bireysel', 'site', 'avm', 'gyo', 'depo', 'emlak', 'family', 'diger')),
  kind       text not null check (kind in ('video', 'sunum')),
  title      text not null check (length(title) between 1 and 120),
  path       text not null unique check (length(path) <= 300),
  size_bytes bigint not null default 0 check (size_bytes >= 0),
  mime       text not null default '',
  created_at timestamptz not null default now(),
  created_by uuid references auth.users(id) on delete set null
);
create index if not exists crm_assets_segment on public.crm_assets (segment, created_at);
alter table public.crm_assets enable row level security;
drop policy if exists crma_admin on public.crm_assets;
create policy crma_admin on public.crm_assets for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select, insert, update, delete on public.crm_assets to authenticated;

create or replace function public.crm_assets_limit() returns trigger
language plpgsql set search_path = public as $$
begin
  if (select count(*) from public.crm_assets where segment = new.segment) >= 6 then
    raise exception 'Bir kitle için en çok 6 dosya eklenebilir' using errcode = 'check_violation';
  end if;
  return new;
end $$;
revoke all on function public.crm_assets_limit() from public, anon, authenticated;
drop trigger if exists crm_assets_limit on public.crm_assets;
create trigger crm_assets_limit before insert on public.crm_assets for each row execute function public.crm_assets_limit();

create or replace function public.crm_templates_touch() returns trigger
language plpgsql set search_path = public as $$
begin
  new.updated_at := now();
  new.updated_by := coalesce(auth.uid(), new.updated_by);
  return new;
end $$;
revoke all on function public.crm_templates_touch() from public, anon, authenticated;
drop trigger if exists crm_templates_touch on public.crm_templates;
create trigger crm_templates_touch before insert or update on public.crm_templates for each row execute function public.crm_templates_touch();

-- ---------------------------------------------------------------------
-- 3. Kova crm-icerik: herkese açık okuma (müşteriye giden bağlantı açılabilsin), yazma ve silme yalnız yönetici.
--    Dosya başına 40 MB; mp4/mov video, PDF ve sunum. Genel Storage sınırı (varsayılan 50 MB) bundan büyük olmalıdır.
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public) values ('crm-icerik', 'crm-icerik', true) on conflict (id) do nothing;
do $$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'storage' and table_name = 'buckets' and column_name = 'file_size_limit')
     and exists (select 1 from information_schema.columns where table_schema = 'storage' and table_name = 'buckets' and column_name = 'allowed_mime_types') then
    update storage.buckets
       set file_size_limit = 41943040,
           allowed_mime_types = array['video/mp4', 'video/quicktime', 'video/x-m4v', 'application/pdf',
                                      'application/vnd.ms-powerpoint',
                                      'application/vnd.openxmlformats-officedocument.presentationml.presentation']
     where id = 'crm-icerik';
  end if;
end $$;

drop policy if exists crmi_read on storage.objects;
create policy crmi_read on storage.objects for select to authenticated using (bucket_id = 'crm-icerik' and public.is_admin());
drop policy if exists crmi_write on storage.objects;
create policy crmi_write on storage.objects for insert to authenticated with check (bucket_id = 'crm-icerik' and public.is_admin());
drop policy if exists crmi_delete on storage.objects;
create policy crmi_delete on storage.objects for delete to authenticated using (bucket_id = 'crm-icerik' and public.is_admin());
