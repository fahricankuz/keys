-- whatsapp crm
-- Yeniden çalıştırılabilir yaz (if not exists / create or replace / drop ... if exists): schema.sql testlerde iki kez çalıştırılır.
-- Yeni tabloda RLS'i aynı dosyada aç, politikaları aynı dosyada yaz. Dışarıdan çağrılan işlevi tests/qa-db.spec.mjs izin listesine ekle.

-- WhatsApp (Meta Cloud API) ile CRM: gelen kutusu, gönderilen ve gelen mesajlar, izin ve vazgeçme kaydı.
-- 1. crm_leads.wa_consent_at: kişinin WhatsApp ticari iletisine izin verdiği an (yönetici elle işaretler; İYS / yazılı onay kaydı dışarıda tutulur).
--    crm_leads.wa_stop_at: kişi "DUR" / "STOP" yazdı ya da yönetici işaretledi; bundan sonra toplu şablon gitmez.
-- 2. wa_messages: konuşma satırları. Yazma yalnız Edge Function'lardan (whatsapp, whatsapp-hook; sunucu anahtarı); yönetici okur, okundu işaretler, siler.
-- 3. wa_ingest / wa_status: webhook'tan gelen mesaj ve durum güncellemesini işler (yalnız sunucu anahtarı çağırır).
-- Yeni sütun ve tablolar eski kodla uyumludur; yeniden çalıştırılabilir.

alter table public.crm_leads add column if not exists wa_consent_at timestamptz;
alter table public.crm_leads add column if not exists wa_stop_at timestamptz;

create table if not exists public.wa_messages (
  id          uuid primary key default gen_random_uuid(),
  lead_id     uuid references public.crm_leads(id) on delete cascade,
  wa_id       text not null check (wa_id ~ '^[0-9]{8,15}$'),
  direction   text not null check (direction in ('in', 'out')),
  kind        text not null default 'text' check (kind in ('text', 'template', 'media', 'other')),
  body        text not null default '' check (length(body) <= 4096),
  template    text not null default '' check (length(template) <= 512),
  wamid       text check (wamid is null or length(wamid) <= 200),
  status      text not null default 'queued' check (status in ('queued', 'sent', 'delivered', 'read', 'failed', 'received')),
  error       text not null default '' check (length(error) <= 500),
  sender_name text not null default '' check (length(sender_name) <= 200),
  created_by  uuid references public.profiles(id) on delete set null,
  created_at  timestamptz not null default now(),
  status_at   timestamptz,
  read_at     timestamptz
);
create unique index if not exists wa_messages_wamid on public.wa_messages (wamid) where wamid is not null;
create index if not exists wa_messages_thread on public.wa_messages (wa_id, created_at desc);
create index if not exists wa_messages_lead on public.wa_messages (lead_id, created_at);
alter table public.wa_messages enable row level security;
drop policy if exists wa_admin_select on public.wa_messages;
create policy wa_admin_select on public.wa_messages for select to authenticated using (public.is_admin());
drop policy if exists wa_admin_update on public.wa_messages;
create policy wa_admin_update on public.wa_messages for update to authenticated using (public.is_admin()) with check (public.is_admin());
drop policy if exists wa_admin_delete on public.wa_messages;
create policy wa_admin_delete on public.wa_messages for delete to authenticated using (public.is_admin());
revoke all on public.wa_messages from anon, authenticated;
grant select, delete on public.wa_messages to authenticated;
grant update (read_at) on public.wa_messages to authenticated;

/** Telefonu uluslararası rakam dizisine çevirir (app/src/domain/wa.js waNumber ile aynı kural); geçersizse boş. */
create or replace function public.wa_norm(p text)
returns text language plpgsql immutable set search_path = public as $$
declare n text := regexp_replace(coalesce(p, ''), '\D', '', 'g');
begin
  if n like '00%' then n := substr(n, 3); end if;
  if length(n) = 11 and n like '0%' then n := '9' || n;
  elsif length(n) = 10 and n like '5%' then n := '90' || n;
  end if;
  return case when length(n) between 11 and 15 then n else '' end;
end $$;
revoke execute on function public.wa_norm(text) from public, anon, authenticated;

/** Gelen mesajı kaydeder: numaradan kişiyi bulur, yinelenen mesajı (aynı wamid) atlar, "DUR" yazana toplu gönderimi kapatır,
    yöneticilere bildirim düşer. Yeni satırın kimliğini döndürür; yinelenmişse null. */
create or replace function public.wa_ingest(p_wa_id text, p_wamid text, p_kind text, p_body text, p_name text, p_at timestamptz default now())
returns uuid language plpgsql security definer set search_path = public as $$
declare lid uuid; lname text; rid uuid; who text;
begin
  select l.id, l.name into lid, lname from public.crm_leads l where public.wa_norm(l.phone) = p_wa_id order by l.updated_at desc limit 1;
  insert into public.wa_messages (lead_id, wa_id, direction, kind, body, wamid, status, sender_name, created_at, status_at)
  values (lid, p_wa_id, 'in', case when p_kind in ('text', 'media') then p_kind else 'other' end, left(coalesce(p_body, ''), 4096), p_wamid, 'received', left(coalesce(p_name, ''), 200), coalesce(p_at, now()), now())
  on conflict (wamid) where wamid is not null do nothing
  returning id into rid;
  if rid is null then return null; end if;
  if lid is not null and lower(btrim(coalesce(p_body, ''))) in ('dur', 'durdur', 'stop', 'iptal', 'çıkış', 'cikis', 'vazgeç', 'vazgec', 'unsubscribe') then
    update public.crm_leads set wa_stop_at = now() where id = lid and wa_stop_at is null;
  end if;
  who := coalesce(nullif(lname, ''), nullif(p_name, ''), '+' || p_wa_id);
  insert into public.notifications (user_id, title, body, url, tag)
  select a.user_id, 'WhatsApp: ' || who, left(coalesce(p_body, ''), 120), '/admin', 'wa-' || p_wamid
  from public.admins a
  on conflict do nothing;
  return rid;
end $$;
revoke execute on function public.wa_ingest(text, text, text, text, text, timestamptz) from public, anon, authenticated;

/** Gönderilen mesajın durumunu ilerletir (sent < delivered < read); failed her durumdan yazılır, geri adım atılmaz. */
create or replace function public.wa_status(p_wamid text, p_status text, p_at timestamptz default now(), p_error text default '')
returns boolean language plpgsql security definer set search_path = public as $$
declare cur text; rank_cur int; rank_new int;
begin
  if p_status not in ('sent', 'delivered', 'read', 'failed') then return false; end if;
  select status into cur from public.wa_messages where wamid = p_wamid and direction = 'out';
  if cur is null then return false; end if;
  rank_cur := case cur when 'queued' then 0 when 'sent' then 1 when 'delivered' then 2 when 'read' then 3 else 4 end;
  rank_new := case p_status when 'sent' then 1 when 'delivered' then 2 when 'read' then 3 else 4 end;
  if rank_new <= rank_cur then return false; end if;
  update public.wa_messages set status = p_status, status_at = coalesce(p_at, now()), error = left(coalesce(p_error, ''), 500) where wamid = p_wamid;
  return true;
end $$;
revoke execute on function public.wa_status(text, text, timestamptz, text) from public, anon, authenticated;
