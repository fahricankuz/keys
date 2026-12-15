-- =====================================================================
-- anahtar — Supabase şeması
-- Supabase panelinde SQL Editor'e yapıştırıp bir kez çalıştırın.
-- Tekrar çalıştırmak güvenlidir (create ... if not exists / or replace).
--
-- İçerik:
--   1. Tablolar
--   2. Yardımcı fonksiyonlar (üyelik, rol)
--   3. Satır düzeyi güvenlik (RLS) politikaları
--   4. Koruma tetikleyicileri (kiracının yetkisi dışındaki değişiklikler)
--   5. Otomatik kayıtlar (profil, ev sahibi üyeliği, ortak alan)
--   6. Davet kabul fonksiyonu
--   7. Bildirim tetikleyicileri
--   8. Günlük hatırlatmalar (pg_cron)
--   9. Dosya deposu (storage) ve anlık güncelleme (realtime)
-- =====================================================================

-- gen_random_uuid() ve md5() Postgres çekirdeğinde; ek uzantı gerekmez.

-- ---------------------------------------------------------------------
-- 1. Tablolar
-- ---------------------------------------------------------------------

create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  role        text not null check (role in ('tenant','landlord')),
  name        text not null default '',
  phone       text not null default '',
  lang        text not null default 'tr',
  settings    jsonb not null default '{}'::jsonb,
  created_at  timestamptz not null default now()
);

create table if not exists public.properties (
  id            text primary key default gen_random_uuid()::text,
  owner_id      uuid not null references public.profiles(id) on delete cascade,
  name          text not null,
  addr          text not null default '',
  rent          numeric not null default 0,
  due_day       int  not null default 1 check (due_day between 1 and 28),
  aidat         numeric not null default 0,
  aidat_payer   text not null default 'Kiracı',
  deposit       numeric not null default 0,
  deposit_note  text not null default '',
  start_date    date not null default current_date,
  contract_end  date not null default (current_date + interval '1 year')::date,
  dask          date,
  value         numeric,
  bills         jsonb not null default '[]'::jsonb,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

-- v4: mülk tipi (Konut/Ofis/Mağaza/Depo), alan, kiracı şirket bilgisi,
-- kira stopajı ve depozito türü. Eski kurulumlarda sütunlar sonradan eklenir.
alter table public.properties add column if not exists prop_type    text not null default 'Konut';
alter table public.properties add column if not exists area         numeric;
alter table public.properties add column if not exists company      jsonb;
alter table public.properties add column if not exists stopaj       boolean not null default false;
alter table public.properties add column if not exists deposit_kind text not null default 'Nakit';
-- v8: yapılandırılmış adres {country, city, district, hood, street, no, unit, note}; "addr" tek satırlık hali olarak kalır.
alter table public.properties add column if not exists address      jsonb;
alter table public.properties drop constraint if exists properties_address_check;
alter table public.properties add constraint properties_address_check check (address is null or (jsonb_typeof(address) = 'object' and length(address::text) <= 2000));
alter table public.properties drop constraint if exists properties_prop_type_check;
alter table public.properties add constraint properties_prop_type_check check (prop_type in ('Konut','Ofis','Mağaza','Depo'));
alter table public.properties drop constraint if exists properties_deposit_kind_check;
alter table public.properties add constraint properties_deposit_kind_check check (deposit_kind in ('Nakit','Teminat mektubu'));

-- İki tarafın da düzenlediği alanlar ayrı tabloda: kiracı kiraya dokunamaz ama
-- tutanağı, çıkış sürecini ve yenileme yanıtını güncelleyebilir.
create table if not exists public.property_shared (
  property_id text primary key references public.properties(id) on delete cascade,
  inspect     jsonb not null default '{"tenantOk":false,"landlordOk":false,"rooms":[]}'::jsonb,
  move_out    jsonb,
  renewal     jsonb,
  updated_at  timestamptz not null default now()
);

create table if not exists public.memberships (
  property_id  text not null references public.properties(id) on delete cascade,
  user_id      uuid not null references public.profiles(id) on delete cascade,
  role         text not null check (role in ('tenant','landlord')),
  display_name text not null default '',
  phone        text not null default '',
  email        text not null default '',
  created_at   timestamptz not null default now(),
  primary key (property_id, user_id)
);

create table if not exists public.invites (
  code         text primary key default upper(substr(md5(gen_random_uuid()::text), 1, 8)),
  property_id  text not null references public.properties(id) on delete cascade,
  name         text not null default '',
  email        text not null default '',
  phone        text not null default '',
  created_by   uuid not null references public.profiles(id) on delete cascade,
  created_at   timestamptz not null default now(),
  expires_at   timestamptz not null default now() + interval '30 days',
  accepted_by  uuid references public.profiles(id) on delete set null,
  accepted_at  timestamptz
);

create table if not exists public.payments (
  property_id   text not null references public.properties(id) on delete cascade,
  month         text not null check (month ~ '^\d{4}-\d{2}$'),
  status        text not null check (status in ('review','partial','approved','rejected')),
  amount        numeric not null default 0,
  paid_on       date,
  receipt_name  text not null default '',
  receipt_path  text,
  note          text,
  reject_reason text,
  approved_at   timestamptz,
  updated_by    uuid default auth.uid(),
  updated_at    timestamptz not null default now(),
  primary key (property_id, month)
);

-- Tahakkuk kalemi (kurumsal yol planı Faz 1): bir mülkün aynı ayda birden çok kalemi olabilir (kira, aidat).
-- due: o ayın tahakkuk tutarı (boşsa mülkteki kira/aidat); method: ödeme yolu (bugün dekont; ileride sanal POS).
alter table public.payments add column if not exists kind   text not null default 'kira';
alter table public.payments add column if not exists due    numeric check (due is null or due >= 0);
alter table public.payments add column if not exists method text not null default 'dekont';
alter table public.payments drop constraint if exists payments_kind_check;
alter table public.payments add constraint payments_kind_check check (kind in ('kira','aidat'));
alter table public.payments drop constraint if exists payments_method_check;
alter table public.payments add constraint payments_method_check check (method in ('dekont','havale','nakit','pos'));
do $$
begin
  if (select array_agg(a.attname::text order by a.attname) from pg_index i
        join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any(i.indkey)
       where i.indrelid = 'public.payments'::regclass and i.indisprimary) <> array['kind','month','property_id'] then
    alter table public.payments drop constraint payments_pkey;
    alter table public.payments add primary key (property_id, month, kind);
  end if;
end $$;

/** Denetim kaydındaki ödeme anahtarı: kira için ay ("2026-10"), diğer kalemler için "aidat:2026-10". */
create or replace function public.pay_ref(k text, m text)
returns text language sql immutable as $$ select case when coalesce(k, 'kira') = 'kira' then m else k || ':' || m end $$;

create table if not exists public.rent_history (
  id          text primary key,
  property_id text not null references public.properties(id) on delete cascade,
  from_date   date not null,
  amount      numeric not null,
  note        text not null default ''
);

create table if not exists public.requests (
  id          text primary key,
  property_id text not null references public.properties(id) on delete cascade,
  cat         text not null,
  title       text not null,
  descr       text not null default '',
  urgency     text not null default 'Normal',
  status      int  not null default 0 check (status between 0 and 3),
  cost        text not null default 'Belirlenmedi',
  cost_ok     boolean not null default false,
  decision    text,
  req_date    date not null default current_date,
  photos      int  not null default 0,
  shots       jsonb not null default '[]'::jsonb,
  log         jsonb not null default '[]'::jsonb,
  quotes      jsonb not null default '[]'::jsonb,
  invoice     jsonb,
  created_by  uuid default auth.uid(),
  updated_at  timestamptz not null default now()
);

create table if not exists public.messages (
  id          text primary key,
  property_id text not null references public.properties(id) on delete cascade,
  from_role   text not null check (from_role in ('tenant','landlord','system')),
  by_user     uuid default auth.uid(),
  body        text not null,
  at          timestamptz not null default now()
);
-- Yazışmaya eklenen fotoğraf (depo yolu). Yalnızca evin üyeleri görür.
alter table public.messages add column if not exists image_path text;

create table if not exists public.documents (
  id          text primary key,
  property_id text not null references public.properties(id) on delete cascade,
  cat         text not null,
  name        text not null,
  path        text,
  uploaded_on date not null default current_date,
  until       date,
  uploaded_by uuid default auth.uid()
);

create table if not exists public.expenses (
  id          text primary key,
  property_id text not null references public.properties(id) on delete cascade,
  cat         text not null,
  amount      numeric not null,
  spent_on    date not null,
  note        text not null default '',
  req_id      text
);

create table if not exists public.notifications (
  id          bigserial primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  property_id text references public.properties(id) on delete cascade,
  title       text not null,
  body        text not null default '',
  url         text not null default '#/',
  tag         text,
  created_at  timestamptz not null default now(),
  read_at     timestamptz
);
-- Aynı hatırlatma aynı gün iki kez gönderilmez.
create unique index if not exists notifications_tag_day
  on public.notifications (user_id, tag, ((created_at at time zone 'UTC')::date)) where tag is not null;

create table if not exists public.push_subscriptions (
  endpoint    text primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  keys        jsonb not null,
  created_at  timestamptz not null default now()
);

-- v5: yönetici ve denetim.
-- admins: yönetici hesapları. Satırı yalnızca SQL Editor'den (ya da service_role) eklenir.
create table if not exists public.admins (
  user_id    uuid primary key references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now()
);

-- reviews: müşterilerin yüklediği dekont, belge ve faturaların denetim kaydı.
-- Yükleyen dışındaki taraf, yönetici onaylayana kadar yüklemeyi ve dosyasını göremez.
create table if not exists public.reviews (
  kind        text not null check (kind in ('payment','document','invoice')),
  property_id text not null references public.properties(id) on delete cascade,
  ref_id      text not null,                 -- ödeme: ay (2026-10); belge: belge kimliği; fatura: talep kimliği
  uploader    uuid references public.profiles(id) on delete set null,
  label       text not null default '',      -- dosya ya da belge adı
  path        text,                          -- depo yolu (evim/<ev>/<dosya>)
  amount      numeric,
  status      text not null default 'pending' check (status in ('pending','approved','rejected')),
  note        text,                          -- red gerekçesi
  reviewed_by uuid references public.profiles(id) on delete set null,
  reviewed_at timestamptz,
  created_at  timestamptz not null default now(),
  primary key (kind, property_id, ref_id)
);
create index if not exists reviews_status on public.reviews (status, created_at desc);
create index if not exists reviews_path   on public.reviews (path);

-- v6: yasaklama ve yönetici denetim kaydı.
-- bans: askıya alınan hesaplar. Satırı yalnızca yönetici işlevi (admin_set_ban) yazar.
create table if not exists public.bans (
  user_id   uuid primary key references public.profiles(id) on delete cascade,
  reason    text not null default '',
  banned_by uuid references public.profiles(id) on delete set null,
  banned_at timestamptz not null default now()
);
-- admin_audit: yöneticinin yaptığı her hassas işlem (yasaklama, mesaj okuma/silme, yükleme kararı).
-- Yalnızca yönetici okur; hiç kimse (yönetici dahil) satırı değiştiremez ya da silemez.
create table if not exists public.admin_audit (
  id       bigserial primary key,
  admin_id uuid references public.profiles(id) on delete set null,
  action   text not null,
  target   text not null default '',
  detail   jsonb not null default '{}'::jsonb,
  at       timestamptz not null default now()
);
create index if not exists admin_audit_at on public.admin_audit (at desc);

create index if not exists memberships_user   on public.memberships (user_id);
create index if not exists payments_prop      on public.payments (property_id);
create index if not exists requests_prop      on public.requests (property_id);
create index if not exists messages_prop_at   on public.messages (property_id, at);
create index if not exists documents_prop     on public.documents (property_id);
create index if not exists expenses_prop      on public.expenses (property_id);
create index if not exists rent_history_prop  on public.rent_history (property_id);
create index if not exists notifications_user on public.notifications (user_id, created_at desc);

-- ---------------------------------------------------------------------
-- 2. Yardımcı fonksiyonlar
-- security definer: RLS politikalarının kendi içinde döngüye girmemesi için.
-- ---------------------------------------------------------------------

create or replace function public.member_role(pid text)
returns text language sql stable security definer set search_path = public as $$
  select role from public.memberships where property_id = pid and user_id = auth.uid()
$$;

create or replace function public.is_member(pid text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.memberships where property_id = pid and user_id = auth.uid())
$$;

create or replace function public.is_owner(pid text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.properties where id = pid and owner_id = auth.uid())
$$;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins where user_id = auth.uid())
$$;
grant execute on function public.is_admin() to authenticated;

create or replace function public.is_banned()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.bans where user_id = auth.uid())
$$;
grant execute on function public.is_banned() to authenticated;

-- Bu yükleme denetimden geçmemiş mi? (kayıt yoksa eski/denetimsiz sayılır, görünür)
-- Uygulama belge ve fatura yollarını "sb:<yol>" biçiminde saklar; depodaki gerçek ad önek olmadan.
create or replace function public.storage_path(v text)
returns text language sql immutable as $$ select nullif(regexp_replace(coalesce(v, ''), '^sb:', ''), '') $$;

-- Görselin küçük kopyası (yol + '.k') asıl dosyanın denetim durumunu izler: onaylanmamış dekontun önizlemesi de görünmez.
create or replace function public.file_review_ok(pth text)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from public.reviews where path in (pth, regexp_replace(pth, '\.k$', '')) and status <> 'approved')
$$;

create or replace function public.review_ok(k text, pid text, rid text)
returns boolean language sql stable security definer set search_path = public as $$
  select not exists (select 1 from public.reviews
                     where kind = k and property_id = pid and ref_id = rid and status <> 'approved')
$$;

-- İki kullanıcı en az bir evi paylaşıyor mu? (profil adlarını görebilmek için)
create or replace function public.shares_property(other uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.memberships a
    join public.memberships b on a.property_id = b.property_id
    where a.user_id = auth.uid() and b.user_id = other
  )
$$;

-- ---------------------------------------------------------------------
-- 3. Satır düzeyi güvenlik
-- ---------------------------------------------------------------------

alter table public.profiles           enable row level security;
alter table public.properties         enable row level security;
alter table public.property_shared    enable row level security;
alter table public.memberships        enable row level security;
alter table public.invites            enable row level security;
alter table public.payments           enable row level security;
alter table public.rent_history       enable row level security;
alter table public.requests           enable row level security;
alter table public.messages           enable row level security;
alter table public.documents          enable row level security;
alter table public.expenses           enable row level security;
alter table public.notifications      enable row level security;
alter table public.push_subscriptions enable row level security;
alter table public.admins             enable row level security;
alter table public.reviews            enable row level security;
alter table public.bans               enable row level security;
alter table public.admin_audit        enable row level security;

-- Politikaları yeniden oluşturabilmek için önce sil.
do $$
declare r record;
begin
  for r in select policyname, tablename from pg_policies where schemaname = 'public' loop
    execute format('drop policy if exists %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

-- profiller
create policy profiles_select on public.profiles for select to authenticated
  using (id = auth.uid() or public.shares_property(id));
create policy profiles_update on public.profiles for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());

-- evler: üyeler okur, yalnızca sahibi yazar; ev sahibi rolündekiler ev ekleyebilir
create policy properties_select on public.properties for select to authenticated
  using (public.is_member(id));
create policy properties_insert on public.properties for insert to authenticated
  with check (owner_id = auth.uid()
              and exists (select 1 from public.profiles where id = auth.uid() and role = 'landlord'));
create policy properties_update on public.properties for update to authenticated
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());
create policy properties_delete on public.properties for delete to authenticated
  using (owner_id = auth.uid());

-- ortak alanlar: üyeler okur ve günceller (ayrıntı tetikleyicide denetlenir)
create policy shared_select on public.property_shared for select to authenticated
  using (public.is_member(property_id));
create policy shared_update on public.property_shared for update to authenticated
  using (public.is_member(property_id)) with check (public.is_member(property_id));

-- üyelikler: üyeler görür; sahibi kiracı çıkarır, kiracı kendisi ayrılabilir.
-- Ekleme yalnızca tetikleyici ve accept_invite() üzerinden olur.
create policy memberships_select on public.memberships for select to authenticated
  using (public.is_member(property_id));
create policy memberships_delete on public.memberships for delete to authenticated
  using ((public.is_owner(property_id) and role = 'tenant') or (user_id = auth.uid() and role = 'tenant'));
create policy memberships_update on public.memberships for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- davetler: yalnızca evin sahibi
create policy invites_owner on public.invites for all to authenticated
  using (public.is_owner(property_id)) with check (public.is_owner(property_id) and created_by = auth.uid());

-- ödemeler: üyeler okur ve yazar; kiracının ne yapabileceği tetikleyicide sınırlı
-- Mülk sahibi, dekontu yönetici onaylayana kadar görmez (bkz. reviews).
create policy payments_select on public.payments for select to authenticated
  using (public.is_admin()
         or (public.is_member(property_id)
             and (public.member_role(property_id) = 'tenant' or public.review_ok('payment', property_id, public.pay_ref(kind, month)))));
create policy payments_insert on public.payments for insert to authenticated
  with check (public.is_member(property_id));
create policy payments_update on public.payments for update to authenticated
  using (public.is_member(property_id)
         and (public.member_role(property_id) = 'tenant' or public.review_ok('payment', property_id, public.pay_ref(kind, month))))
  with check (public.is_member(property_id));

-- kira tutarı geçmişi: üyeler okur, sahibi yazar
create policy rent_history_select on public.rent_history for select to authenticated
  using (public.is_member(property_id));
create policy rent_history_write on public.rent_history for all to authenticated
  using (public.is_owner(property_id)) with check (public.is_owner(property_id));

-- talepler
create policy requests_select on public.requests for select to authenticated
  using (public.is_member(property_id));
create policy requests_insert on public.requests for insert to authenticated
  with check (public.is_member(property_id));
create policy requests_update on public.requests for update to authenticated
  using (public.is_member(property_id)) with check (public.is_member(property_id));

-- mesajlar: gönderen rolü üyelikle uyuşmalı; düzenleme/silme yok
create policy messages_select on public.messages for select to authenticated
  using (public.is_member(property_id));
create policy messages_insert on public.messages for insert to authenticated
  with check (public.is_member(property_id)
              and (by_user = auth.uid())
              and (from_role = 'system' or from_role = public.member_role(property_id)));

-- belgeler
-- Belgeyi yükleyen kendi belgesini her zaman görür; karşı taraf yönetici onayından sonra.
create policy documents_select on public.documents for select to authenticated
  using (public.is_admin() or uploaded_by = auth.uid()
         or (public.is_member(property_id) and public.review_ok('document', property_id, id)));
create policy documents_insert on public.documents for insert to authenticated
  with check (public.is_member(property_id) and uploaded_by = auth.uid());
create policy documents_update on public.documents for update to authenticated
  using (uploaded_by = auth.uid() or (public.is_owner(property_id) and public.review_ok('document', property_id, id)));
create policy documents_delete on public.documents for delete to authenticated
  using (uploaded_by = auth.uid() or (public.is_owner(property_id) and public.review_ok('document', property_id, id)));

-- giderler: kiracı hiç görmez
create policy expenses_owner on public.expenses for all to authenticated
  using (public.is_owner(property_id)) with check (public.is_owner(property_id));

-- yönetici: denetim için ilgili tabloları okur (yazma yetkisi yalnızca reviews kararında)
create policy admins_self on public.admins for select to authenticated using (user_id = auth.uid());
create policy profiles_admin on public.profiles for select to authenticated using (public.is_admin());
create policy properties_admin on public.properties for select to authenticated using (public.is_admin());
create policy memberships_admin on public.memberships for select to authenticated using (public.is_admin());
create policy requests_admin on public.requests for select to authenticated using (public.is_admin());
create policy invites_admin on public.invites for select to authenticated using (public.is_admin());
create policy shared_admin on public.property_shared for select to authenticated using (public.is_admin());

-- denetim kayıtları: yönetici hepsini okur ve karar verir; yükleyen kendi yüklemesinin durumunu görür.
create policy reviews_select on public.reviews for select to authenticated
  using (public.is_admin() or uploader = auth.uid());
create policy reviews_decide on public.reviews for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- bildirimler ve abonelikler: kişiye özel
create policy notifications_own on public.notifications for select to authenticated
  using (user_id = auth.uid());
create policy notifications_read on public.notifications for update to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy notifications_delete on public.notifications for delete to authenticated
  using (user_id = auth.uid());
create policy push_own on public.push_subscriptions for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- yasaklama kayıtları: yönetici hepsini, kullanıcı yalnızca kendininkini (askıya alındığını öğrenmek için) okur
create policy bans_admin on public.bans for select to authenticated using (public.is_admin());
create policy bans_self  on public.bans for select to authenticated using (user_id = auth.uid());
create policy audit_admin on public.admin_audit for select to authenticated using (public.is_admin());

-- Askıya alınmış hesap hiçbir içerik tablosunu okuyamaz ya da yazamaz (kısıtlayıcı politika:
-- diğer tüm politikalara ek olarak sağlanması gerekir). profiles'ta yalnızca güncelleme kapanır;
-- böylece uygulama oturumu açıp "askıya alındı" bilgisini gösterebilir.
do $$
declare t text;
begin
  foreach t in array array['properties','property_shared','memberships','invites','payments','rent_history',
                           'requests','messages','documents','expenses','notifications','push_subscriptions','reviews'] loop
    execute format('create policy not_banned on public.%I as restrictive for all to authenticated
                    using (not public.is_banned()) with check (not public.is_banned())', t);
  end loop;
end $$;
create policy not_banned on public.profiles as restrictive for update to authenticated
  using (not public.is_banned()) with check (not public.is_banned());

-- ---------------------------------------------------------------------
-- 4. Koruma tetikleyicileri
-- auth.uid() boşsa (sunucu, cron) denetim yapılmaz.
-- ---------------------------------------------------------------------

create or replace function public.guard_payments()
returns trigger language plpgsql security definer set search_path = public as $$
declare r text := public.member_role(new.property_id);
begin
  if auth.uid() is null or r = 'landlord' or public.is_admin() then return new; end if;
  if new.status in ('approved','rejected') and (tg_op = 'INSERT' or old.status is distinct from new.status) then
    raise exception 'Ödemeyi yalnızca mülk sahibi onaylayabilir ya da reddedebilir' using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and old.status = 'approved' then
    raise exception 'Onaylanmış ödeme değiştirilemez' using errcode = '42501';
  end if;
  new.approved_at := case when tg_op = 'UPDATE' then old.approved_at else null end;
  return new;
end $$;
drop trigger if exists guard_payments on public.payments;
create trigger guard_payments before insert or update on public.payments
  for each row execute function public.guard_payments();

create or replace function public.guard_requests()
returns trigger language plpgsql security definer set search_path = public as $$
declare r text := public.member_role(new.property_id);
begin
  if auth.uid() is null or r = 'landlord' then new.updated_at := now(); return new; end if;
  if new.cost is distinct from old.cost
     or new.decision is distinct from old.decision
     or new.quotes is distinct from old.quotes
     or new.invoice is distinct from old.invoice then
    raise exception 'Masraf, karar, teklif ve faturayı yalnızca mülk sahibi değiştirebilir' using errcode = '42501';
  end if;
  if new.status <> old.status and new.status <> 3 then
    raise exception 'Kiracı talebi yalnızca kapatabilir' using errcode = '42501';
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists guard_requests on public.requests;
create trigger guard_requests before update on public.requests
  for each row execute function public.guard_requests();

-- Bir taraf karşı tarafın onayını yalnızca geri alabilir (true → false), veremez.
create or replace function public.guard_shared()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  r text := public.member_role(new.property_id);
  other_flag text;
begin
  if auth.uid() is null then new.updated_at := now(); return new; end if;
  other_flag := case when r = 'tenant' then 'landlordOk' else 'tenantOk' end;

  if coalesce((new.inspect ->> other_flag)::boolean, false)
     and not coalesce((old.inspect ->> other_flag)::boolean, false) then
    raise exception 'Karşı tarafın tutanak onayı verilemez' using errcode = '42501';
  end if;

  if new.move_out is not null then
    if coalesce((new.move_out ->> other_flag)::boolean, false)
       and not coalesce((old.move_out ->> other_flag)::boolean, false) then
      raise exception 'Karşı tarafın çıkış onayı verilemez' using errcode = '42501';
    end if;
    if r = 'tenant' then
      if (new.move_out -> 'deductions') is distinct from (old.move_out -> 'deductions')
         or (new.move_out -> 'refunded') is distinct from (old.move_out -> 'refunded') then
        raise exception 'Kesinti ve iadeyi yalnızca mülk sahibi girebilir' using errcode = '42501';
      end if;
    end if;
  end if;
  if r = 'tenant' and old.move_out is null and new.move_out is not null then
    null; -- kiracı da çıkış sürecini başlatabilir
  end if;
  if r = 'tenant' and old.move_out is not null and new.move_out is null then
    raise exception 'Çıkış sürecini yalnızca mülk sahibi iptal edebilir' using errcode = '42501';
  end if;

  if r = 'tenant' and new.renewal is distinct from old.renewal then
    if old.renewal is null
       or (old.renewal ->> 'status') <> 'sent'
       or (new.renewal ->> 'status') <> 'accepted'
       or (new.renewal - 'status') is distinct from (old.renewal - 'status') then
      raise exception 'Kiracı yenileme teklifini yalnızca kabul edebilir' using errcode = '42501';
    end if;
  end if;

  new.updated_at := now();
  return new;
end $$;
drop trigger if exists guard_shared on public.property_shared;
create trigger guard_shared before update on public.property_shared
  for each row execute function public.guard_shared();

-- Rol, kayıttan sonra değiştirilemez.
create or replace function public.guard_profile()
returns trigger language plpgsql as $$
begin
  if auth.uid() is not null and new.role is distinct from old.role then
    raise exception 'Hesap rolü değiştirilemez' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists guard_profile on public.profiles;
create trigger guard_profile before update on public.profiles
  for each row execute function public.guard_profile();

create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin new.updated_at := now(); return new; end $$;
drop trigger if exists touch_properties on public.properties;
create trigger touch_properties before update on public.properties
  for each row execute function public.touch_updated_at();
drop trigger if exists touch_payments on public.payments;
create trigger touch_payments before update on public.payments
  for each row execute function public.touch_updated_at();

-- ---------------------------------------------------------------------
-- 5. Otomatik kayıtlar
-- ---------------------------------------------------------------------

-- Yeni kullanıcı → profil (ad ve rol kayıt formundan gelir).
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, role, name, lang, phone)
  values (
    new.id,
    case when new.raw_user_meta_data ->> 'role' = 'landlord' then 'landlord' else 'tenant' end,
    coalesce(new.raw_user_meta_data ->> 'name', split_part(new.email, '@', 1)),
    coalesce(new.raw_user_meta_data ->> 'lang', 'tr'),
    left(coalesce(new.raw_user_meta_data ->> 'phone', ''), 30)
  )
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Yeni ev → sahibi üye olur, ortak alan satırı ve ilk kira kaydı açılır.
create or replace function public.handle_new_property()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.memberships (property_id, user_id, role, display_name)
  select new.id, new.owner_id, 'landlord', p.name from public.profiles p where p.id = new.owner_id
  on conflict do nothing;
  insert into public.property_shared (property_id) values (new.id) on conflict do nothing;
  insert into public.rent_history (id, property_id, from_date, amount, note)
  values (new.id || ':' || new.start_date, new.id, new.start_date, new.rent, 'Sözleşme başlangıcı')
  on conflict do nothing;
  return new;
end $$;
drop trigger if exists on_property_created on public.properties;
create trigger on_property_created after insert on public.properties
  for each row execute function public.handle_new_property();

-- ---------------------------------------------------------------------
-- 6. Davet kabulü
-- Kiracı, ev sahibinin paylaştığı kodu girer; üyelik açılır.
-- ---------------------------------------------------------------------

create or replace function public.accept_invite(invite_code text)
returns text language plpgsql security definer set search_path = public as $$
declare
  inv public.invites;
  me  public.profiles;
begin
  select * into me from public.profiles where id = auth.uid();
  if me.id is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.is_banned() then raise exception 'Hesap askıya alındı' using errcode = '42501'; end if;
  if me.role <> 'tenant' then raise exception 'Davetler kiracı hesapları içindir' using errcode = '22023'; end if;

  select * into inv from public.invites where code = upper(trim(invite_code)) for update;
  if inv.code is null then raise exception 'Davet kodu bulunamadı' using errcode = 'P0002'; end if;
  if inv.accepted_by is not null and inv.accepted_by <> me.id then
    raise exception 'Bu davet kullanılmış' using errcode = '22023';
  end if;
  if inv.expires_at < now() then raise exception 'Davetin süresi dolmuş' using errcode = '22023'; end if;

  insert into public.memberships (property_id, user_id, role, display_name, phone, email)
  values (inv.property_id, me.id, 'tenant', coalesce(nullif(me.name, ''), inv.name), coalesce(nullif(me.phone, ''), inv.phone),
          coalesce((select email from auth.users where id = me.id), inv.email))
  on conflict (property_id, user_id) do nothing;

  update public.invites set accepted_by = me.id, accepted_at = now() where code = inv.code;

  insert into public.messages (id, property_id, from_role, by_user, body)
  values (gen_random_uuid()::text, inv.property_id, 'system', null, me.name || ' eve katıldı');

  return inv.property_id;
end $$;
grant execute on function public.accept_invite(text) to authenticated;

-- Hesap silme (KVKK): kullanıcı kendi hesabını ve sahibi olduğu evleri siler.
-- Kiracı olduğu evlerdeki mesajları, ev sahibinin kayıtları için korunur (gönderen boşalır).
create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  update public.messages set by_user = null where by_user = auth.uid();
  delete from auth.users where id = auth.uid();
end $$;
grant execute on function public.delete_my_account() to authenticated;

-- ---------------------------------------------------------------------
-- 7. Bildirimler
-- Olaylar sunucuda bildirime dönüşür; uygulama kapalı olsa da gider.
-- notifications tablosuna eklenen her satır, Database Webhook ile
-- "push" Edge Function'ını tetikler (kurulum kılavuzuna bakın).
-- ---------------------------------------------------------------------

create or replace function public.notify_members(
  pid text, target_role text, title text, body text,
  tenant_url text, landlord_url text, skip_user uuid default auth.uid(), tag text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into public.notifications (user_id, property_id, title, body, url, tag)
  select m.user_id, pid, title, left(body, 240),
         case when m.role = 'tenant' then tenant_url else landlord_url end, tag
  from public.memberships m
  where m.property_id = pid
    and (target_role is null or m.role = target_role)
    and (skip_user is null or m.user_id <> skip_user)
  on conflict do nothing;
end $$;

create or replace function public.prop_name(pid text)
returns text language sql stable security definer set search_path = public as $$
  select name from public.properties where id = pid
$$;

create or replace function public.fmt_tl(n numeric)
returns text language sql immutable as $$
  select '₺' || replace(to_char(round(n), 'FM999G999G999G999'), ',', '.')
$$;

create or replace function public.on_payment_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  pname text := public.prop_name(new.property_id);
  lurl  text := '#/mulk-sahibi/mulk/' || new.property_id || '/odeme';
begin
  -- Dekont geldi bildirimi, yönetici onayladıktan sonra gider (bkz. on_review_change).
  if new.status = 'approved' and (tg_op = 'INSERT' or old.status is distinct from 'approved') then
    perform public.notify_members(new.property_id, 'tenant', 'Ödemen onaylandı',
      new.month || case when new.kind = 'aidat' then ' aidatı' else ' kirası' end || ' onaylandı.', '#/kiraci/odemeler', lurl);
  elsif new.status = 'rejected' and (tg_op = 'INSERT' or old.status is distinct from 'rejected') then
    perform public.notify_members(new.property_id, 'tenant', 'Dekont reddedildi',
      coalesce(new.reject_reason, 'Mülk sahibi dekontu onaylamadı.'), '#/kiraci/odemeler', lurl);
  end if;
  return new;
end $$;
drop trigger if exists on_payment_change on public.payments;
create trigger on_payment_change after insert or update on public.payments
  for each row execute function public.on_payment_change();

create or replace function public.on_request_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  steps text[] := array['Açıldı','Görüldü','İşlemde','Çözüldü'];
  turl  text := '#/kiraci/talepler/' || new.id;
  lurl  text := '#/mulk-sahibi/mulk/' || new.property_id || '/talep?s=talep&id=' || new.id;
begin
  if tg_op = 'INSERT' then
    perform public.notify_members(new.property_id, 'landlord', public.prop_name(new.property_id) || ': yeni talep',
      new.title || case when new.urgency = 'Acil' then ' · Acil' else '' end, turl, lurl);
  elsif new.status <> old.status then
    perform public.notify_members(new.property_id, null, 'Talep güncellendi',
      new.title || ' → ' || steps[new.status + 1], turl, lurl);
  elsif new.cost is distinct from old.cost then
    perform public.notify_members(new.property_id, 'tenant', 'Masraf önerisi',
      new.title || ': masraf ' || new.cost || ' olarak önerildi.', turl, lurl);
  end if;
  return new;
end $$;
drop trigger if exists on_request_change on public.requests;
create trigger on_request_change after insert or update on public.requests
  for each row execute function public.on_request_change();

create or replace function public.on_message()
returns trigger language plpgsql security definer set search_path = public as $$
declare sender text;
begin
  if new.from_role = 'system' then return new; end if;
  select display_name into sender from public.memberships where property_id = new.property_id and user_id = new.by_user;
  perform public.notify_members(new.property_id, null, coalesce(nullif(sender, ''), 'Yeni mesaj'), coalesce(nullif(new.body, ''), 'Fotoğraf gönderdi'),
    '#/kiraci/mesajlar', '#/mulk-sahibi/mulk/' || new.property_id || '/mesaj', new.by_user);
  return new;
end $$;
drop trigger if exists on_message on public.messages;
create trigger on_message after insert on public.messages
  for each row execute function public.on_message();

create or replace function public.on_shared_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  pname text := public.prop_name(new.property_id);
  p     public.properties;
  cikis_t text := '#/kiraci/belgeler/cikis';
  cikis_l text := '#/mulk-sahibi/mulk/' || new.property_id || '/cikis';
begin
  -- Yenileme teklifi
  if (new.renewal ->> 'status') is distinct from (old.renewal ->> 'status') then
    if new.renewal ->> 'status' = 'sent' then
      perform public.notify_members(new.property_id, 'tenant', 'Yenileme teklifi geldi',
        'Yeni dönem için ' || public.fmt_tl((new.renewal ->> 'amount')::numeric) || ' önerildi.', '#/kiraci/odemeler',
        '#/mulk-sahibi/mulk/' || new.property_id || '/odeme');
    elsif new.renewal ->> 'status' = 'accepted' then
      -- Kabul edilen tutar sözleşme bitişinden itibaren geçerli olur.
      select * into p from public.properties where id = new.property_id;
      insert into public.rent_history (id, property_id, from_date, amount, note)
      values (p.id || ':' || p.contract_end, p.id, p.contract_end, (new.renewal ->> 'amount')::numeric,
              'Yenileme · TÜFE %' || coalesce(new.renewal ->> 'cpi', '?'))
      on conflict (id) do update set amount = excluded.amount, note = excluded.note;
      perform public.notify_members(new.property_id, 'landlord', pname || ': teklif kabul edildi',
        public.fmt_tl((new.renewal ->> 'amount')::numeric) || ' yeni dönem kirası olarak kabul edildi.',
        '#/kiraci/odemeler', '#/mulk-sahibi/mulk/' || new.property_id || '/odeme');
    end if;
  end if;

  -- Çıkış süreci
  if old.move_out is null and new.move_out is not null then
    perform public.notify_members(new.property_id, null, pname || ': çıkış süreci başladı',
      'Odaları birlikte değerlendirip kesintileri onaylayın.', cikis_t, cikis_l);
  elsif new.move_out is not null and (new.move_out -> 'refunded') is distinct from (old.move_out -> 'refunded')
        and new.move_out -> 'refunded' is not null and jsonb_typeof(new.move_out -> 'refunded') = 'object' then
    perform public.notify_members(new.property_id, 'tenant', 'Depozito iadesi yapıldı',
      public.fmt_tl((new.move_out -> 'refunded' ->> 'amount')::numeric) || ' iade edildi.', cikis_t, cikis_l);
  elsif new.move_out is not null
        and coalesce((new.move_out ->> 'tenantOk')::boolean, false) and coalesce((new.move_out ->> 'landlordOk')::boolean, false)
        and not (coalesce((old.move_out ->> 'tenantOk')::boolean, false) and coalesce((old.move_out ->> 'landlordOk')::boolean, false)) then
    perform public.notify_members(new.property_id, null, pname || ': çıkış hesabı onaylandı',
      'İki taraf da onayladı; iade tutarı kesinleşti.', cikis_t, cikis_l);
  end if;
  return new;
end $$;
drop trigger if exists on_shared_change on public.property_shared;
create trigger on_shared_change after update on public.property_shared
  for each row execute function public.on_shared_change();

-- ---------------------------------------------------------------------
-- 8. Günlük hatırlatmalar
-- Her sabah çalışır; eşik gününe denk gelen hatırlatmaları üretir.
-- Eşikler kullanıcının ayarlarından (profiles.settings) okunur.
-- ---------------------------------------------------------------------

create or replace function public.daily_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare
  p      public.properties;
  mb     public.memberships;
  s      jsonb;
  mkey   text := to_char(today, 'YYYY-MM');
  due    date;
  paid   text;
  soon   date;   -- yaklaşan vade: bu ayın vadesi geçtiyse gelecek ayınki (ayın 1'i vadeli kira için ay sonunda hatırlatma)
  spaid  text;
  n      int := 0;
  before int;
begin
  select count(*) into before from public.notifications;

  for p in select * from public.properties loop
    continue when p.start_date > today;                      -- sözleşme henüz başlamadı
    due := make_date(extract(year from today)::int, extract(month from today)::int, p.due_day);
    -- İlk ayda vade, sözleşme başlangıcından önceye düşmez (yeni eklenen mülk için "kira gecikti" gitmez).
    if to_char(p.start_date, 'YYYY-MM') = mkey and p.start_date > due then due := p.start_date; end if;
    select status into paid from public.payments where property_id = p.id and month = mkey and kind = 'kira';
    soon := case when due >= today then due
                 else make_date(extract(year from (today + interval '1 month'))::int, extract(month from (today + interval '1 month'))::int, p.due_day) end;
    select status into spaid from public.payments where property_id = p.id and month = to_char(soon, 'YYYY-MM') and kind = 'kira';

    for mb in select * from public.memberships where property_id = p.id loop
      select settings into s from public.profiles where id = mb.user_id;

      -- Ayarlardan kapatılan hatırlatma türleri atlanır (varsayılan açık).
      -- Kira günü yaklaşıyor: kiracıya ve mülk sahibine (ödeme henüz yoksa).
      if spaid is null and coalesce((s ->> 'remindRent')::boolean, true)
         and soon - today = coalesce((s ->> 'rentDays')::int, 3) and soon <= p.contract_end then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id,
                case when mb.role = 'tenant' then 'Kira günü yaklaşıyor' else p.name || ': kira günü yaklaşıyor' end,
                case when mb.role = 'tenant'
                     then p.name || ': ' || public.fmt_tl(p.rent) || ', son gün ' || to_char(soon, 'DD.MM.YYYY') || '.'
                     else public.fmt_tl(p.rent) || ' kira ' || to_char(soon, 'DD.MM.YYYY') || ' tarihinde ödenecek; henüz dekont yok.' end,
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'rent-soon-' || p.id)
        on conflict do nothing;
      end if;

      -- Kira günü (kiracı; ödeme henüz yoksa)
      if mb.role = 'tenant' and paid is null and due = today and coalesce((s ->> 'remindRent')::boolean, true) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, 'Bugün kira günü', p.name || ': ' || public.fmt_tl(p.rent) || '. Ödeyince dekontu yükle.',
                '#/kiraci/odemeler', 'rent-due-' || p.id)
        on conflict do nothing;
      end if;

      -- Kira gecikti: vadeden sonraki gün ve ardından haftada bir, iki tarafa
      if (paid is null or paid = 'rejected') and today > due and (today - due) % 7 = 1
         and coalesce((s ->> 'lateNotice')::boolean, true) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id,
                case when mb.role = 'tenant' then 'Kira gecikti' else p.name || ': kira gecikti' end,
                to_char(due, 'DD.MM.YYYY') || ' vadeli kira ' || (today - due) || ' gündür ödenmedi.',
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'rent-late-' || p.id)
        on conflict do nothing;
      end if;

      -- Sözleşme yenileme
      if coalesce((s ->> 'remindRenew')::boolean, true)
         and p.contract_end - today in (coalesce((s ->> 'renewDays')::int, 60), 30, 7) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, p.name || ': sözleşme yenileme',
                'Sözleşme ' || to_char(p.contract_end, 'DD.MM.YYYY') || ' tarihinde yenileniyor (' || (p.contract_end - today) || ' gün).',
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'renew-' || p.id)
        on conflict do nothing;
      end if;

      -- DASK (ev sahibi)
      if mb.role = 'landlord' and p.dask is not null and coalesce((s ->> 'remindIns')::boolean, true)
         and p.dask - today in (coalesce((s ->> 'insDays')::int, 30), 7) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, p.name || ': DASK yenileme',
                'Poliçe ' || to_char(p.dask, 'DD.MM.YYYY') || ' tarihinde bitiyor.',
                '#/mulk-sahibi/mulk/' || p.id || '/belge', 'dask-' || p.id)
        on conflict do nothing;
      end if;
    end loop;
  end loop;

  -- Tahliye taahhütnamesi tarihleri
  insert into public.notifications (user_id, property_id, title, body, url, tag)
  select m.user_id, d.property_id, 'Tahliye tarihi yaklaşıyor',
         'Taahhütnamedeki tarih: ' || to_char(d.until, 'DD.MM.YYYY'),
         case when m.role = 'tenant' then '#/kiraci/belgeler' else '#/mulk-sahibi/mulk/' || d.property_id || '/belge' end,
         'evict-' || d.id
  from public.documents d
  join public.memberships m on m.property_id = d.property_id
  left join public.profiles pr on pr.id = m.user_id
  where d.cat = 'Tahliye taahhütnamesi' and d.until is not null
    and coalesce((pr.settings ->> 'remindEvict')::boolean, true)
    and d.until - today in (coalesce((pr.settings ->> 'evictDays')::int, 90), 30, 7)
  on conflict do nothing;

  select count(*) - before into n from public.notifications;
  return n;
end $$;

-- pg_cron varsa her gün 09:00 (İstanbul, UTC+3) çalıştır.
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'evim-daily-reminders';
    perform cron.schedule('evim-daily-reminders', '0 6 * * *', 'select public.daily_reminders()');
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 9. Dosya deposu ve anlık güncelleme
-- Dosya yolu: <ev kimliği>/<dosya>. Yalnızca o evin üyeleri erişir.
-- ---------------------------------------------------------------------

insert into storage.buckets (id, name, public) values ('evim', 'evim', false)
on conflict (id) do nothing;

drop policy if exists evim_read on storage.objects;
drop policy if exists evim_write on storage.objects;
drop policy if exists evim_delete on storage.objects;
drop policy if exists evim_not_banned on storage.objects;
-- Denetime bağlı dosyalar (dekont, belge, fatura): yükleyen ve yönetici her zaman, ev üyeleri onaydan sonra okur.
create policy evim_read on storage.objects for select to authenticated
  using (bucket_id = 'evim' and (
    public.is_admin() or owner = auth.uid()
    or (public.is_member((storage.foldername(name))[1])
        and public.file_review_ok(storage.objects.name))));
create policy evim_write on storage.objects for insert to authenticated
  with check (bucket_id = 'evim' and public.is_member((storage.foldername(name))[1]));
create policy evim_delete on storage.objects for delete to authenticated
  using (bucket_id = 'evim' and public.is_owner((storage.foldername(name))[1]));
create policy evim_not_banned on storage.objects as restrictive for all to authenticated
  using (not public.is_banned()) with check (not public.is_banned());

do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['properties','property_shared','memberships','payments','rent_history',
                             'requests','messages','documents','expenses','notifications','reviews'] loop
      if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 10. Yönetici denetimi
-- Dekont, belge ve fatura yüklenince reviews'a "pending" kayıt düşer; yönetici
-- onaylayana kadar yükleyen dışındaki taraf bunları (ve dosyalarını) göremez.
-- Aynı dosya yeniden yüklenirse denetim baştan başlar.
-- ---------------------------------------------------------------------

create or replace function public.upsert_review(
  k text, pid text, rid text, who uuid, lbl text, pth text, amt numeric)
returns void language plpgsql security definer set search_path = public as $$
begin
  -- guard_reviews bu çağrıyı (yükleme sonrası sıfırlama) engellemesin.
  perform set_config('kiracim.sistem', '1', true);
  insert into public.reviews (kind, property_id, ref_id, uploader, label, path, amount)
  values (k, pid, rid, who, coalesce(lbl, ''), pth, amt)
  on conflict (kind, property_id, ref_id) do update
    set uploader = excluded.uploader, label = excluded.label, path = excluded.path, amount = excluded.amount,
        status = 'pending', note = null, reviewed_by = null, reviewed_at = null, created_at = now();
  perform set_config('kiracim.sistem', '0', true);
end $$;

-- Dekont: kiracı yükleyince ya da dekont/tutar değişince.
create or replace function public.track_payment_review()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.member_role(new.property_id) is not distinct from 'landlord' or public.is_admin() then return new; end if;
  if new.status not in ('review','partial') then return new; end if;
  if tg_op = 'INSERT'
     or new.receipt_path is distinct from old.receipt_path
     or new.receipt_name is distinct from old.receipt_name
     or new.amount is distinct from old.amount then
    perform public.upsert_review('payment', new.property_id, public.pay_ref(new.kind, new.month), auth.uid(), new.receipt_name, new.receipt_path, new.amount);
  end if;
  return new;
end $$;
drop trigger if exists track_payment_review on public.payments;
create trigger track_payment_review after insert or update on public.payments
  for each row execute function public.track_payment_review();

-- Belge: yükleyen kim olursa olsun.
create or replace function public.track_document_review()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' or new.path is distinct from old.path or new.name is distinct from old.name then
    perform public.upsert_review('document', new.property_id, new.id, coalesce(new.uploaded_by, auth.uid()), new.name, public.storage_path(new.path), null);
  end if;
  return new;
end $$;
drop trigger if exists track_document_review on public.documents;
create trigger track_document_review after insert or update on public.documents
  for each row execute function public.track_document_review();

-- Fatura: mülk sahibi talebe fatura eklediğinde.
create or replace function public.track_invoice_review()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.invoice is null or public.is_admin() then return new; end if;
  if tg_op = 'INSERT' or (new.invoice -> 'path') is distinct from (old.invoice -> 'path')
     or (new.invoice -> 'amount') is distinct from (old.invoice -> 'amount') then
    perform public.upsert_review('invoice', new.property_id, new.id, auth.uid(), coalesce(new.invoice ->> 'name', 'fatura'),
                                 public.storage_path(new.invoice ->> 'path'), nullif(new.invoice ->> 'amount', '')::numeric);
  end if;
  return new;
end $$;
drop trigger if exists track_invoice_review on public.requests;
create trigger track_invoice_review after insert or update on public.requests
  for each row execute function public.track_invoice_review();

-- Yalnızca yönetici karar verir; karar alanları dışında bir şey değişmez.
create or replace function public.guard_reviews()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or coalesce(current_setting('kiracim.sistem', true), '0') = '1' then return new; end if;
  if not public.is_admin() then
    raise exception 'Denetim kararını yalnızca yönetici verebilir' using errcode = '42501';
  end if;
  if new.kind is distinct from old.kind or new.property_id is distinct from old.property_id or new.ref_id is distinct from old.ref_id
     or new.uploader is distinct from old.uploader or new.label is distinct from old.label
     or new.path is distinct from old.path or new.amount is distinct from old.amount then
    raise exception 'Yüklemenin kendisi değiştirilemez' using errcode = '42501';
  end if;
  if new.status = 'rejected' and coalesce(btrim(new.note), '') = '' then
    raise exception 'Red için gerekçe yazılmalı' using errcode = '22023';
  end if;
  if new.status is distinct from old.status then
    new.reviewed_by := auth.uid();
    new.reviewed_at := now();
  end if;
  return new;
end $$;
drop trigger if exists guard_reviews on public.reviews;
create trigger guard_reviews before update on public.reviews
  for each row execute function public.guard_reviews();

-- Karar sonrası: ilgili kayda yansıt ve bildirim gönder.
create or replace function public.on_review_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare pname text := public.prop_name(new.property_id);
begin
  if new.status is not distinct from old.status or new.status = 'pending' then return new; end if;

  if new.kind = 'payment' then
    if new.status = 'approved' then
      perform public.notify_members(new.property_id, 'landlord', pname || ': dekont geldi',
        case when new.ref_id like 'aidat:%' then substr(new.ref_id, 7) || ' aidatı' else new.ref_id || ' kirası' end
          || ' için ' || public.fmt_tl(coalesce(new.amount, 0)) || ' ödendi.',
        '#/kiraci/odemeler', '#/mulk-sahibi/mulk/' || new.property_id || '/odeme', null);
    else
      -- Reddedilen dekont kiracıya gerekçesiyle döner; kiracı yeniden yükleyebilir.
      update public.payments set status = 'rejected', reject_reason = 'Denetim: ' || new.note
       where property_id = new.property_id and public.pay_ref(kind, month) = new.ref_id and status in ('review','partial');
    end if;

  elsif new.kind = 'document' then
    if new.status = 'approved' then
      perform public.notify_members(new.property_id, null, pname || ': yeni belge', new.label,
        '#/kiraci/belgeler', '#/mulk-sahibi/mulk/' || new.property_id || '/belge', new.uploader);
    elsif new.uploader is not null then
      insert into public.notifications (user_id, property_id, title, body, url)
      values (new.uploader, new.property_id, 'Belgen kabul edilmedi', new.label || ': ' || new.note,
              case when public.member_role(new.property_id) = 'landlord' then '#/mulk-sahibi/mulk/' || new.property_id || '/belge' else '#/kiraci/belgeler' end);
    end if;

  elsif new.kind = 'invoice' then
    if new.status = 'approved' then
      perform public.notify_members(new.property_id, 'tenant', pname || ': fatura eklendi', new.label,
        '#/kiraci/talepler/' || new.ref_id, '', null);
    elsif new.uploader is not null then
      insert into public.notifications (user_id, property_id, title, body, url)
      values (new.uploader, new.property_id, 'Faturan kabul edilmedi', new.label || ': ' || new.note,
              '#/mulk-sahibi/mulk/' || new.property_id || '/talep');
    end if;
  end if;
  return new;
end $$;
drop trigger if exists on_review_change on public.reviews;
create trigger on_review_change after update on public.reviews
  for each row execute function public.on_review_change();

-- Yönetici paneli: tüm kullanıcılar (e-postayla). Yalnızca yöneticiye döner.
drop function if exists public.admin_users();
create or replace function public.admin_users()
returns table (id uuid, email text, name text, role text, phone text, created_at timestamptz,
               is_admin boolean, subscribed boolean, expires_at timestamptz,
               banned boolean, ban_reason text, banned_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return query
    select p.id, u.email::text, p.name, p.role, p.phone, p.created_at,
           exists (select 1 from public.admins a where a.user_id = p.id),
           coalesce(s.active and (s.expires_at is null or s.expires_at > now()), false),
           s.expires_at,
           b.user_id is not null, b.reason, b.banned_at
    from public.profiles p
    left join auth.users u on u.id = p.id
    left join public.subscriptions s on s.user_id = p.id
    left join public.bans b on b.user_id = p.id
    order by p.created_at desc;
end $$;
grant execute on function public.admin_users() to authenticated;

-- Yönetici işlemi kaydı (yalnızca bu dosyadaki yönetici işlevleri çağırır).
create or replace function public.audit(act text, tgt text, det jsonb default '{}'::jsonb)
returns void language sql security definer set search_path = public as $$
  insert into public.admin_audit (admin_id, action, target, detail) values (auth.uid(), act, tgt, coalesce(det, '{}'::jsonb))
$$;
revoke execute on function public.audit(text, text, jsonb) from public, authenticated;

-- Yasakla / yasağı kaldır. Yönetici kendini ya da başka bir yöneticiyi yasaklayamaz.
-- Yasak, (1) bans satırıyla tüm verilere erişimi keser, (2) Supabase Auth'ta girişi ve token yenilemeyi
-- kapatır, (3) açık oturumları siler. Üçüncü adım Supabase dışı ortamda (testte) atlanır.
create or replace function public.admin_set_ban(uid uuid, ban boolean, why text default '')
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if uid = auth.uid() then raise exception 'Kendini yasaklayamazsın' using errcode = '22023'; end if;
  if exists (select 1 from public.admins where user_id = uid) then raise exception 'Yönetici yasaklanamaz' using errcode = '22023'; end if;
  if not exists (select 1 from public.profiles where id = uid) then raise exception 'Kullanıcı bulunamadı' using errcode = 'P0002'; end if;
  if ban then
    if coalesce(trim(why), '') = '' then raise exception 'Yasaklama için gerekçe yaz' using errcode = '22023'; end if;
    insert into public.bans (user_id, reason, banned_by) values (uid, trim(why), auth.uid())
    on conflict (user_id) do update set reason = excluded.reason, banned_by = excluded.banned_by, banned_at = now();
  else
    delete from public.bans where user_id = uid;
  end if;
  begin
    update auth.users set banned_until = case when ban then 'infinity'::timestamptz else null end where id = uid;
    if ban then delete from auth.sessions where user_id = uid; end if;
  exception when undefined_column or undefined_table then null;
  end;
  perform public.audit(case when ban then 'user.ban' else 'user.unban' end, uid::text, jsonb_build_object('reason', coalesce(trim(why), '')));
end $$;
grant execute on function public.admin_set_ban(uuid, boolean, text) to authenticated;

-- Yazışma listesi: mülk başına son mesaj ve sayı (içerik değil, özet). Yalnızca yöneticiye döner.
create or replace function public.admin_threads()
returns table (property_id text, name text, owner_id uuid, owner_name text, tenants text,
               msg_count bigint, last_at timestamptz, last_body text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return query
    select p.id, p.name, p.owner_id, o.name,
           coalesce((select string_agg(coalesce(nullif(m.display_name, ''), pr.name), ', ')
                     from public.memberships m left join public.profiles pr on pr.id = m.user_id
                     where m.property_id = p.id and m.role = 'tenant'), ''),
           (select count(*) from public.messages x where x.property_id = p.id),
           lm.at, lm.body
    from public.properties p
    left join public.profiles o on o.id = p.owner_id
    left join lateral (select x.at, x.body from public.messages x where x.property_id = p.id order by x.at desc limit 1) lm on true
    where exists (select 1 from public.messages x where x.property_id = p.id)
    order by lm.at desc;
end $$;
grant execute on function public.admin_threads() to authenticated;

-- Bir mülkün yazışması. Her okuma denetim kaydına yazılır.
create or replace function public.admin_messages(pid text, lim int default 300)
returns table (id text, at timestamptz, from_role text, by_user uuid, by_name text, body text, image_path text)
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  perform public.audit('messages.view', pid);
  return query
    select m.id, m.at, m.from_role, m.by_user, pr.name, m.body, m.image_path
    from public.messages m left join public.profiles pr on pr.id = m.by_user
    where m.property_id = pid
    order by m.at desc limit greatest(1, least(coalesce(lim, 300), 1000));
end $$;
grant execute on function public.admin_messages(text, int) to authenticated;

-- Uygunsuz mesajı siler (içerik kaydı tutulmaz; kim, hangi mülk, ne zaman denetim kaydında kalır).
create or replace function public.admin_delete_message(mid text)
returns void language plpgsql security definer set search_path = public as $$
declare m public.messages;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  select * into m from public.messages where id = mid;
  if m.id is null then raise exception 'Mesaj bulunamadı' using errcode = 'P0002'; end if;
  delete from public.messages where id = mid;
  perform public.audit('message.delete', m.property_id, jsonb_build_object('message', mid, 'by', m.by_user));
end $$;
grant execute on function public.admin_delete_message(text) to authenticated;

create or replace function public.admin_audit_log(lim int default 200)
returns table (id bigint, at timestamptz, admin_name text, action text, target text, detail jsonb)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return query
    select a.id, a.at, pr.name, a.action, a.target, a.detail
    from public.admin_audit a left join public.profiles pr on pr.id = a.admin_id
    order by a.at desc, a.id desc limit greatest(1, least(coalesce(lim, 200), 1000));
end $$;
grant execute on function public.admin_audit_log(int) to authenticated;

-- Yükleme kararları da denetim kaydına düşer.
create or replace function public.audit_review()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status is distinct from old.status and new.status in ('approved','rejected') and auth.uid() is not null then
    perform public.audit('review.' || new.status, new.kind || ':' || new.property_id || ':' || new.ref_id,
                         jsonb_build_object('note', new.note));
  end if;
  return new;
end $$;
drop trigger if exists audit_review on public.reviews;
create trigger audit_review after update on public.reviews
  for each row execute function public.audit_review();

-- Denetim kaydı olmayan eski yüklemeler (bu bölüm eklenmeden önce yüklenenler) onaylı sayılır.
insert into public.reviews (kind, property_id, ref_id, uploader, label, path, amount, status, note)
select 'document', property_id, id, uploaded_by, name, public.storage_path(path), null, 'approved', null from public.documents
on conflict do nothing;
insert into public.reviews (kind, property_id, ref_id, uploader, label, path, amount, status, note)
select 'payment', property_id, public.pay_ref(kind, month), null, receipt_name, receipt_path, amount, 'approved', null
from public.payments where status in ('review','partial','approved','rejected') and (receipt_path is not null or receipt_name <> '')
on conflict do nothing;
insert into public.reviews (kind, property_id, ref_id, uploader, label, path, amount, status, note)
select 'invoice', property_id, id, null, coalesce(invoice ->> 'name', 'fatura'), public.storage_path(invoice ->> 'path'),
       nullif(invoice ->> 'amount', '')::numeric, 'approved', null
from public.requests where invoice is not null
on conflict do nothing;

-- ---------------------------------------------------------------------
-- Yetkiler (Supabase varsayılanlarıyla aynı; açıkça yazıldı)
-- ---------------------------------------------------------------------
grant usage on schema public to authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant usage, select on all sequences in schema public to authenticated;
revoke execute on function public.daily_reminders(date) from public;

-- ---------------------------------------------------------------------
-- v4 veri güncellemesi: "Ev sahibi" değeri "Mülk sahibi" oldu.
-- Tekrar çalıştırmak zararsızdır. Talep tetikleyicisi bu sırada kapatılır ki
-- eski kayıtlar için "masraf önerildi" bildirimi gitmesin.
-- ---------------------------------------------------------------------
alter table public.requests disable trigger on_request_change;
update public.requests set cost = 'Mülk sahibi' where cost = 'Ev sahibi';
alter table public.requests enable trigger on_request_change;
update public.properties set aidat_payer = 'Mülk sahibi' where aidat_payer = 'Ev sahibi';
update public.properties set bills = replace(bills::text, '"Ev sahibi"', '"Mülk sahibi"')::jsonb
  where bills::text like '%"Ev sahibi"%';

-- =====================================================================
-- Mülk sahibi aboneliği
--
-- Kiracılar ücretsizdir. Mülk sahibi hesabı açılınca deneme süresi başlar;
-- süre bitince abonelik yoksa kayıtları salt okunur olur (okuma, mesajlaşma,
-- dışa aktarma ve hesap silme açık kalır). Abonelik durumu mağazalardan
-- (App Store, Google Play, web) RevenueCat üzerinden gelir ve yalnızca
-- sunucu fonksiyonu yazar: supabase/functions/billing.
-- =====================================================================

create table if not exists public.subscriptions (
  user_id        uuid primary key references public.profiles(id) on delete cascade,
  entitlement    text not null default 'pro',
  product_id     text,
  store          text,             -- app_store | play_store | stripe | rc_billing | promotional
  period_type    text,             -- normal | trial | intro
  expires_at     timestamptz,      -- null: süresiz (ör. promosyon)
  active         boolean not null default false,
  will_renew     boolean not null default false,
  billing_issue  boolean not null default false,
  environment    text,             -- production | sandbox
  updated_at     timestamptz not null default now()
);
alter table public.subscriptions enable row level security;
drop policy if exists subs_read_own on public.subscriptions;
create policy subs_read_own on public.subscriptions for select to authenticated using (user_id = auth.uid());
-- Yazma yetkisi yok: satırları yalnızca service_role (billing fonksiyonu) yazar.
grant select on public.subscriptions to authenticated;
revoke insert, update, delete on public.subscriptions from authenticated;

/** Deneme süresi (gün). Uygulama bu değeri my_access() ile okur. */
create or replace function public.trial_days() returns int language sql immutable as $$ select 30 $$;

/** Kullanıcının erişim durumu: rol, deneme, abonelik. */
create or replace function public.access_state(uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  p public.profiles;
  s public.subscriptions;
  subscribed boolean;
  trial_end timestamptz;
begin
  select * into p from public.profiles where id = uid;
  if p.id is null then return jsonb_build_object('access', false); end if;
  select * into s from public.subscriptions where user_id = uid;
  subscribed := s.user_id is not null and s.active and (s.expires_at is null or s.expires_at > now());
  trial_end := p.created_at + make_interval(days => public.trial_days());
  return jsonb_build_object(
    'role', p.role,
    'access', p.role = 'tenant' or subscribed or now() < trial_end,
    'subscribed', subscribed,
    'inTrial', not subscribed and now() < trial_end,
    'trialEnds', trial_end,
    'trialDays', public.trial_days(),
    'expiresAt', s.expires_at,
    'store', s.store,
    'productId', s.product_id,
    'willRenew', coalesce(s.will_renew, false),
    'billingIssue', coalesce(s.billing_issue, false)
  );
end $$;

create or replace function public.my_access() returns jsonb
language sql stable security definer set search_path = public as $$ select public.access_state(auth.uid()) $$;
grant execute on function public.my_access() to authenticated;
revoke execute on function public.access_state(uuid) from public;

create or replace function public.has_access(uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((public.access_state(uid)->>'access')::boolean, false)
$$;

/** Aboneliği olmayan mülk sahibinin yazmasını engeller. Kiracının işlemleri
    (dekont, talep, yenileme kabulü…) mülk sahibinin aboneliğinden etkilenmez. */
create or replace function public.require_access()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;
  if (select role from public.profiles where id = auth.uid()) = 'landlord'
     and not public.has_access(auth.uid()) then
    raise exception 'Abonelik gerekli: deneme süren bitti' using errcode = 'EV402';
  end if;
  return new;
end $$;

do $$
declare t text;
begin
  foreach t in array array['properties','payments','rent_history','requests','documents',
                           'expenses','property_shared','invites'] loop
    execute format('drop trigger if exists require_access on public.%I', t);
    execute format('create trigger require_access before insert or update on public.%I
                    for each row execute function public.require_access()', t);
  end loop;
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'subscriptions') then
    alter publication supabase_realtime add table public.subscriptions;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- Telefon uygulaması bildirimleri: cihaz anahtarları (iOS APNs, Android FCM).
-- Kullanıcı yalnızca kendi cihazlarını görür ve yazar; push fonksiyonu okur.
-- ---------------------------------------------------------------------
create table if not exists public.device_tokens (
  token       text primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  platform    text not null check (platform in ('ios','android')),
  created_at  timestamptz not null default now()
);
create index if not exists device_tokens_user on public.device_tokens (user_id);
alter table public.device_tokens enable row level security;
drop policy if exists device_own on public.device_tokens;
create policy device_own on public.device_tokens for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
grant select, insert, update, delete on public.device_tokens to authenticated;

-- ---------------------------------------------------------------------
-- İç işlevlerin dışarıdan çağrılmasını kapat.
-- Supabase, public şemasındaki işlevleri RPC olarak herkese (anon, authenticated) açar; security definer
-- olan bu üçü RLS'yi aşar. Yabancı biri bildirim gönderebilir, bir yüklemenin denetim durumunu sıfırlayabilirdi.
-- Tetikleyiciler (security definer) sahibin yetkisiyle çalışır; bu kapanıştan etkilenmez.
-- ---------------------------------------------------------------------
revoke execute on function public.notify_members(text, text, text, text, text, text, uuid, text) from public, anon, authenticated;
revoke execute on function public.upsert_review(text, text, text, uuid, text, text, numeric) from public, anon, authenticated;
revoke execute on function public.prop_name(text) from public, anon, authenticated;

-- =====================================================================
-- 12. Ekip, paketler, destek talepleri, işlem kaydı, toplu içe aktarma
-- Bu bölüm önceki bölümlerin üzerine eklenir; tekrar çalıştırmak güvenlidir.
-- =====================================================================

-- ---- Roller: ekip hesabı ve ekip üyeliği ----------------------------
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('tenant','landlord','team'));
-- Yöneticinin verdiği ek deneme günü (kullanıcı değiştiremez; guard_profile denetler).
alter table public.profiles add column if not exists extra_trial_days int not null default 0;

alter table public.memberships drop constraint if exists memberships_role_check;
alter table public.memberships add constraint memberships_role_check check (role in ('tenant','landlord','agent','accountant','staff'));

alter table public.invites add column if not exists role  text not null default 'tenant';
alter table public.invites add column if not exists scope text not null default 'property';
alter table public.invites drop constraint if exists invites_role_check;
alter table public.invites add constraint invites_role_check check (role in ('tenant','agent','accountant','staff'));
alter table public.invites drop constraint if exists invites_scope_check;
alter table public.invites add constraint invites_scope_check check (scope in ('property','portfolio'));

alter table public.documents add column if not exists note text not null default '';

-- Mülk sahibinin ekibi. scope 'portfolio': bütün mülkler (sonradan eklenenler dahil); 'property': memberships'teki mülkler.
create table if not exists public.team_members (
  owner_id   uuid not null references public.profiles(id) on delete cascade,
  member_id  uuid not null references public.profiles(id) on delete cascade,
  role       text not null check (role in ('agent','accountant','staff')),
  scope      text not null default 'property' check (scope in ('property','portfolio')),
  created_at timestamptz not null default now(),
  primary key (owner_id, member_id)
);
alter table public.team_members enable row level security;
drop policy if exists team_read on public.team_members;
create policy team_read on public.team_members for select to authenticated
  using (owner_id = auth.uid() or member_id = auth.uid() or public.is_admin());

-- Yeni kullanıcı: kayıt formundaki rol (kiracı, mülk sahibi, ekip).
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, role, name, lang)
  values (
    new.id,
    case new.raw_user_meta_data ->> 'role' when 'landlord' then 'landlord' when 'team' then 'team' else 'tenant' end,
    coalesce(new.raw_user_meta_data ->> 'name', split_part(new.email, '@', 1)),
    coalesce(new.raw_user_meta_data ->> 'lang', 'tr')
  )
  on conflict (id) do nothing;
  return new;
end $$;

-- Rol ve ek deneme günü kullanıcı tarafından değiştirilemez.
create or replace function public.guard_profile()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and new.role is distinct from old.role then
    raise exception 'Hesap rolü değiştirilemez' using errcode = '42501';
  end if;
  if auth.uid() is not null and not public.is_admin() and new.extra_trial_days is distinct from old.extra_trial_days then
    raise exception 'Deneme süresi değiştirilemez' using errcode = '42501';
  end if;
  return new;
end $$;

/** Rolün izinleri (uygulamadaki domain/team.js ile aynı). */
create or replace function public.member_can(pid text, perm text)
returns boolean language sql stable security definer set search_path = public as $$
  select case public.member_role(pid)
    when 'landlord'   then true
    when 'agent'      then perm in ('pay','decide','request','message','document','shared','expense_read','expense')
    when 'staff'      then perm in ('request','message','document')
    when 'accountant' then perm in ('expense_read')
    when 'tenant'     then perm in ('pay','request','message','document','shared')
    else false end
$$;
grant execute on function public.member_can(text, text) to authenticated;

-- Yazışmada gönderen rolü: ekip üyesi mülk sahibi tarafında yazar.
create or replace function public.msg_side(pid text)
returns text language sql stable security definer set search_path = public as $$
  select case when public.member_role(pid) = 'tenant' then 'tenant' else 'landlord' end
$$;

drop policy if exists messages_select on public.messages;
create policy messages_select on public.messages for select to authenticated
  using (public.is_member(property_id) and public.member_role(property_id) <> 'accountant');
drop policy if exists messages_insert on public.messages;
create policy messages_insert on public.messages for insert to authenticated
  with check (public.member_can(property_id, 'message')
              and by_user = auth.uid()
              and (from_role = 'system' or from_role = public.msg_side(property_id)));

drop policy if exists payments_insert on public.payments;
create policy payments_insert on public.payments for insert to authenticated
  with check (public.member_can(property_id, 'pay'));
drop policy if exists payments_update on public.payments;
create policy payments_update on public.payments for update to authenticated
  using (public.member_can(property_id, 'pay')
         and (public.member_role(property_id) = 'tenant' or public.review_ok('payment', property_id, public.pay_ref(kind, month))))
  with check (public.member_can(property_id, 'pay'));

drop policy if exists requests_insert on public.requests;
create policy requests_insert on public.requests for insert to authenticated
  with check (public.member_can(property_id, 'request'));
drop policy if exists requests_update on public.requests;
create policy requests_update on public.requests for update to authenticated
  using (public.member_can(property_id, 'request')) with check (public.member_can(property_id, 'request'));

drop policy if exists documents_insert on public.documents;
create policy documents_insert on public.documents for insert to authenticated
  with check (public.member_can(property_id, 'document') and uploaded_by = auth.uid());
drop policy if exists documents_update on public.documents;
create policy documents_update on public.documents for update to authenticated
  using (uploaded_by = auth.uid() or ((public.is_owner(property_id) or public.member_role(property_id) = 'agent') and public.review_ok('document', property_id, id)));
drop policy if exists documents_delete on public.documents;
create policy documents_delete on public.documents for delete to authenticated
  using (uploaded_by = auth.uid() or ((public.is_owner(property_id) or public.member_role(property_id) = 'agent') and public.review_ok('document', property_id, id)));

drop policy if exists shared_update on public.property_shared;
create policy shared_update on public.property_shared for update to authenticated
  using (public.member_can(property_id, 'shared')) with check (public.member_can(property_id, 'shared'));

-- Giderler: sahibi ve emlakçı yazar, muhasebeci okur; kiracı ve personel hiç görmez.
drop policy if exists expenses_owner on public.expenses;
drop policy if exists expenses_read on public.expenses;
drop policy if exists expenses_write on public.expenses;
create policy expenses_read on public.expenses for select to authenticated
  using (public.member_can(property_id, 'expense_read'));
create policy expenses_write on public.expenses for all to authenticated
  using (public.member_can(property_id, 'expense')) with check (public.member_can(property_id, 'expense'));

-- Koruma tetikleyicileri: emlakçı mülk sahibi gibi davranır; muhasebeci ve personel yetkisi dışını yazamaz.
create or replace function public.guard_payments()
returns trigger language plpgsql security definer set search_path = public as $$
declare r text := public.member_role(new.property_id);
begin
  if auth.uid() is null or r in ('landlord','agent') or public.is_admin() then return new; end if;
  if r <> 'tenant' then raise exception 'Bu rol ödeme kaydı değiştiremez' using errcode = '42501'; end if;
  if new.kind = 'aidat' and (select aidat_payer from public.properties where id = new.property_id) is distinct from 'Kiracı' then
    raise exception 'Bu mülkün aidatını mülk sahibi öder' using errcode = '42501';
  end if;
  if new.status in ('approved','rejected') and (tg_op = 'INSERT' or old.status is distinct from new.status) then
    raise exception 'Ödemeyi yalnızca mülk sahibi onaylayabilir ya da reddedebilir' using errcode = '42501';
  end if;
  if tg_op = 'UPDATE' and old.status = 'approved' then
    raise exception 'Onaylanmış ödeme değiştirilemez' using errcode = '42501';
  end if;
  new.approved_at := case when tg_op = 'UPDATE' then old.approved_at else null end;
  return new;
end $$;

create or replace function public.guard_requests()
returns trigger language plpgsql security definer set search_path = public as $$
declare r text := public.member_role(new.property_id);
begin
  if auth.uid() is null or r in ('landlord','agent','staff') then new.updated_at := now(); return new; end if;
  if r <> 'tenant' then raise exception 'Bu rol talepleri değiştiremez' using errcode = '42501'; end if;
  if new.cost is distinct from old.cost
     or new.decision is distinct from old.decision
     or new.quotes is distinct from old.quotes
     or new.invoice is distinct from old.invoice then
    raise exception 'Masraf, karar, teklif ve faturayı yalnızca mülk sahibi değiştirebilir' using errcode = '42501';
  end if;
  if new.status <> old.status and new.status <> 3 then
    raise exception 'Kiracı talebi yalnızca kapatabilir' using errcode = '42501';
  end if;
  new.updated_at := now();
  return new;
end $$;

-- Ortak alan koruması: emlakçı mülk sahibi tarafındadır.
create or replace function public.guard_shared()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  r text := case when public.member_role(new.property_id) = 'tenant' then 'tenant' else 'landlord' end;
  other_flag text;
begin
  if auth.uid() is null then new.updated_at := now(); return new; end if;
  if not public.member_can(new.property_id, 'shared') then
    raise exception 'Bu rol tutanak ve çıkış kaydını değiştiremez' using errcode = '42501';
  end if;
  other_flag := case when r = 'tenant' then 'landlordOk' else 'tenantOk' end;
  if coalesce((new.inspect ->> other_flag)::boolean, false)
     and not coalesce((old.inspect ->> other_flag)::boolean, false) then
    raise exception 'Karşı tarafın tutanak onayı verilemez' using errcode = '42501';
  end if;
  if new.move_out is not null then
    if coalesce((new.move_out ->> other_flag)::boolean, false)
       and not coalesce((old.move_out ->> other_flag)::boolean, false) then
      raise exception 'Karşı tarafın çıkış onayı verilemez' using errcode = '42501';
    end if;
    if r = 'tenant' and ((new.move_out -> 'deductions') is distinct from (old.move_out -> 'deductions')
                         or (new.move_out -> 'refunded') is distinct from (old.move_out -> 'refunded')) then
      raise exception 'Kesinti ve iadeyi yalnızca mülk sahibi girebilir' using errcode = '42501';
    end if;
  end if;
  if r = 'tenant' and old.move_out is not null and new.move_out is null then
    raise exception 'Çıkış sürecini yalnızca mülk sahibi iptal edebilir' using errcode = '42501';
  end if;
  if r = 'tenant' and new.renewal is distinct from old.renewal then
    if old.renewal is null or (old.renewal ->> 'status') <> 'sent' or (new.renewal ->> 'status') <> 'accepted'
       or (new.renewal - 'status') is distinct from (old.renewal - 'status') then
      raise exception 'Kiracı yenileme teklifini yalnızca kabul edebilir' using errcode = '42501';
    end if;
  end if;
  new.updated_at := now();
  return new;
end $$;

-- Yeni mülk: sahibi üye olur; tüm portföye atanmış ekip üyeleri de eklenir.
create or replace function public.handle_new_property()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.memberships (property_id, user_id, role, display_name)
  select new.id, new.owner_id, 'landlord', p.name from public.profiles p where p.id = new.owner_id
  on conflict do nothing;
  insert into public.memberships (property_id, user_id, role, display_name)
  select new.id, t.member_id, t.role, p.name from public.team_members t join public.profiles p on p.id = t.member_id
  where t.owner_id = new.owner_id and t.scope = 'portfolio'
  on conflict do nothing;
  insert into public.property_shared (property_id) values (new.id) on conflict do nothing;
  insert into public.rent_history (id, property_id, from_date, amount, note)
  values (new.id || ':' || new.start_date, new.id, new.start_date, new.rent, 'Sözleşme başlangıcı')
  on conflict do nothing;
  return new;
end $$;

-- ---- İşlem kaydı ----------------------------------------------------
create table if not exists public.activity (
  id          bigserial primary key,
  owner_id    uuid references public.profiles(id) on delete cascade,
  property_id text references public.properties(id) on delete set null,
  actor       uuid references public.profiles(id) on delete set null,
  actor_role  text,
  entity      text not null,
  action      text not null,
  ref         text not null default '',
  detail      jsonb not null default '{}'::jsonb,
  at          timestamptz not null default now()
);
create index if not exists activity_owner_at on public.activity (owner_id, at desc);
alter table public.activity enable row level security;
drop policy if exists activity_none on public.activity;  -- okuma activity_feed() ile

create or replace function public.log_activity(pid text, ent text, act text, rf text, det jsonb, own uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare o uuid := coalesce(own, (select owner_id from public.properties where id = pid));
begin
  if auth.uid() is null then return; end if;
  -- Hesap silinirken (profil ve evler zincirleme silinir) kayıt yazılmaz; yoksa yabancı anahtar hatası silmeyi durdurur.
  if not exists (select 1 from public.profiles where id = auth.uid()) then return; end if;
  if o is not null and not exists (select 1 from public.profiles where id = o) then return; end if;
  insert into public.activity (owner_id, property_id, actor, actor_role, entity, action, ref, detail)
  values (o, pid, auth.uid(),
          coalesce(public.member_role(pid), (select role from public.profiles where id = auth.uid())), ent, act, coalesce(rf, ''), coalesce(det, '{}'::jsonb));
end $$;
revoke execute on function public.log_activity(text, text, text, text, jsonb, uuid) from public, anon, authenticated;

/** Satır değişikliğini kaydeder; güncellemede yalnızca değişen alanlar yazılır. */
create or replace function public.track_activity()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  n jsonb := case when tg_op = 'DELETE' then '{}'::jsonb else to_jsonb(new) end;
  o jsonb := case when tg_op = 'INSERT' then '{}'::jsonb else to_jsonb(old) end;
  rec jsonb := case when tg_op = 'DELETE' then o else n end;
  pid text := coalesce(rec ->> 'property_id', case when tg_table_name = 'properties' then rec ->> 'id' end);
  det jsonb := '{}'::jsonb;
  k text;
begin
  if auth.uid() is null then return null; end if;
  -- Mülk silinirken bağlı satırların silinmesi ayrıca kaydedilmez (mülk artık yok).
  if tg_op = 'DELETE' and tg_table_name <> 'properties' and not exists (select 1 from public.properties where id = pid) then return null; end if;
  if tg_op = 'UPDATE' then
    for k in select key from jsonb_each(n) loop
      if k not in ('updated_at') and (n -> k) is distinct from (o -> k) then det := det || jsonb_build_object(k, n -> k); end if;
    end loop;
    if det = '{}'::jsonb then return null; end if;
  else
    det := rec - 'body' - 'inspect';
  end if;
  perform public.log_activity(case when tg_table_name = 'properties' and tg_op = 'DELETE' then null else pid end,
    tg_table_name, lower(tg_op), coalesce(rec ->> 'month', rec ->> 'id', rec ->> 'code', ''), det,
    case when tg_table_name = 'properties' then (rec ->> 'owner_id')::uuid end);
  return null;
end $$;

do $$
declare t text;
begin
  foreach t in array array['payments','requests','documents','expenses','property_shared','properties','rent_history','memberships','invites'] loop
    execute format('drop trigger if exists track_activity on public.%I', t);
    execute format('create trigger track_activity after insert or update or delete on public.%I
                    for each row execute function public.track_activity()', t);
  end loop;
end $$;

/** Mülk sahibinin (ya da ekip üyesinin eriştiği mülklerin) işlem kaydı. */
create or replace function public.activity_feed(lim int default 200, pid text default null)
returns table (id bigint, property_id text, actor_name text, actor_role text, entity text, action text, ref text, detail jsonb, at timestamptz)
language sql stable security definer set search_path = public as $$
  select a.id, a.property_id, p.name, a.actor_role, a.entity, a.action, a.ref, a.detail, a.at
  from public.activity a left join public.profiles p on p.id = a.actor
  where (pid is null or a.property_id = pid)
    and (a.owner_id = auth.uid()
         or (a.property_id is not null and public.member_role(a.property_id) in ('landlord','agent','accountant','staff')))
  order by a.at desc
  limit least(greatest(lim, 1), 1000)
$$;
grant execute on function public.activity_feed(int, text) to authenticated;

-- ---- Davet kabulü (kiracı ya da ekip) --------------------------------
create or replace function public.accept_invite(invite_code text)
returns text language plpgsql security definer set search_path = public as $$
declare
  inv public.invites;
  me  public.profiles;
  pid text;
begin
  select * into me from public.profiles where id = auth.uid();
  if me.id is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.is_banned() then raise exception 'Hesap askıya alındı' using errcode = '42501'; end if;

  select * into inv from public.invites where code = upper(trim(invite_code)) for update;
  if inv.code is null then raise exception 'Davet kodu bulunamadı' using errcode = 'P0002'; end if;
  if inv.accepted_by is not null and inv.accepted_by <> me.id then raise exception 'Bu davet kullanılmış' using errcode = '22023'; end if;
  if inv.expires_at < now() then raise exception 'Davetin süresi dolmuş' using errcode = '22023'; end if;

  if inv.role = 'tenant' then
    if me.role <> 'tenant' then raise exception 'Bu davet kiracı hesapları içindir' using errcode = '22023'; end if;
    insert into public.memberships (property_id, user_id, role, display_name, phone, email)
    values (inv.property_id, me.id, 'tenant', coalesce(nullif(me.name, ''), inv.name), coalesce(nullif(me.phone, ''), inv.phone),
            coalesce((select email from auth.users where id = me.id), inv.email))
    on conflict (property_id, user_id) do nothing;
    insert into public.messages (id, property_id, from_role, by_user, body)
    values (gen_random_uuid()::text, inv.property_id, 'system', null, me.name || ' eve katıldı');
  else
    if me.role not in ('team','landlord') then raise exception 'Ekip davetleri ekip ya da mülk sahibi hesapları içindir' using errcode = '22023'; end if;
    if me.id = inv.created_by then raise exception 'Kendi davetini kullanamazsın' using errcode = '22023'; end if;
    insert into public.team_members (owner_id, member_id, role, scope) values (inv.created_by, me.id, inv.role, inv.scope)
    on conflict (owner_id, member_id) do update set role = excluded.role,
      scope = case when public.team_members.scope = 'portfolio' then 'portfolio' else excluded.scope end;
    for pid in select id from public.properties
               where owner_id = inv.created_by and (inv.scope = 'portfolio' or id = inv.property_id) loop
      insert into public.memberships (property_id, user_id, role, display_name, email)
      values (pid, me.id, inv.role, me.name, coalesce((select email from auth.users where id = me.id), ''))
      on conflict (property_id, user_id) do update set role = excluded.role where public.memberships.role <> 'landlord';
    end loop;
    perform public.log_activity(inv.property_id, 'team', 'join', me.id::text, jsonb_build_object('role', inv.role, 'scope', inv.scope), inv.created_by);
  end if;

  update public.invites set accepted_by = me.id, accepted_at = now() where code = inv.code;
  return inv.property_id;
end $$;
grant execute on function public.accept_invite(text) to authenticated;

/** Davet kodunun sahibini oturum açmadan gösterir (/katil sayfası). Kişisel veri dönmez. */
create or replace function public.invite_preview(invite_code text)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('role', i.role, 'scope', i.scope, 'owner', o.name, 'property', p.name,
                            'valid', i.accepted_by is null and i.expires_at > now())
  from public.invites i join public.properties p on p.id = i.property_id join public.profiles o on o.id = i.created_by
  where i.code = upper(trim(invite_code))
$$;
grant execute on function public.invite_preview(text) to anon, authenticated;

/** Mülk sahibinin ekibi: kişi, rol, kapsam ve atandığı mülkler. */
create or replace function public.team_list()
returns table (user_id uuid, name text, email text, role text, scope text, property_ids text[], created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select t.member_id, p.name, u.email::text, t.role, t.scope,
         coalesce(array(select m.property_id from public.memberships m join public.properties pr on pr.id = m.property_id
                        where m.user_id = t.member_id and pr.owner_id = t.owner_id), '{}'), t.created_at
  from public.team_members t join public.profiles p on p.id = t.member_id left join auth.users u on u.id = t.member_id
  where t.owner_id = auth.uid()
  order by t.created_at
$$;
grant execute on function public.team_list() to authenticated;

/** Rol ve kapsamı değiştirir; 'property' kapsamında yalnız pids mülklerine erişir. */
create or replace function public.team_set(member uuid, new_role text, new_scope text, pids text[] default '{}')
returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.team_members where owner_id = auth.uid() and member_id = member) then
    raise exception 'Bu kişi ekibinde değil' using errcode = '42501';
  end if;
  if new_role not in ('agent','accountant','staff') or new_scope not in ('property','portfolio') then
    raise exception 'Geçersiz rol' using errcode = '22023';
  end if;
  update public.team_members set role = new_role, scope = new_scope where owner_id = auth.uid() and member_id = member;
  delete from public.memberships m using public.properties p
   where m.property_id = p.id and p.owner_id = auth.uid() and m.user_id = member and m.role <> 'landlord'
     and new_scope = 'property' and not (m.property_id = any(pids));
  insert into public.memberships (property_id, user_id, role, display_name)
  select p.id, member, new_role, pr.name from public.properties p join public.profiles pr on pr.id = member
  where p.owner_id = auth.uid() and (new_scope = 'portfolio' or p.id = any(pids))
  on conflict (property_id, user_id) do update set role = excluded.role where public.memberships.role <> 'landlord';
  perform public.log_activity(null, 'team', 'set', member::text, jsonb_build_object('role', new_role, 'scope', new_scope), auth.uid());
end $$;
grant execute on function public.team_set(uuid, text, text, text[]) to authenticated;

/** Ekipten çıkarır. owner verilirse ekip üyesi o mülk sahibinin ekibinden kendisi ayrılır. */
create or replace function public.team_remove(member uuid, owner uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare own uuid := coalesce(owner, auth.uid());
begin
  if own <> auth.uid() and member <> auth.uid() then raise exception 'Yetki yok' using errcode = '42501'; end if;
  delete from public.team_members where owner_id = own and member_id = member;
  delete from public.memberships m using public.properties p
   where m.property_id = p.id and p.owner_id = own and m.user_id = member and m.role in ('agent','accountant','staff');
  perform public.log_activity(null, 'team', 'remove', member::text, '{}'::jsonb, own);
end $$;
grant execute on function public.team_remove(uuid, uuid) to authenticated;

-- Ekip üyeleri mülk sahibinin davet listesini okumaz; mülk sahibi kendi ekip davetlerini görür ve siler (invites_owner).

-- ---- Okundu bilgisi -------------------------------------------------
create table if not exists public.message_reads (
  user_id     uuid not null references public.profiles(id) on delete cascade,
  property_id text not null references public.properties(id) on delete cascade,
  read_at     timestamptz not null default now(),
  primary key (user_id, property_id)
);
alter table public.message_reads enable row level security;
drop policy if exists reads_own on public.message_reads;
create policy reads_own on public.message_reads for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid() and public.is_member(property_id));

-- ---- Destek talepleri ("Bize ulaş") ---------------------------------
create table if not exists public.support_requests (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid references public.profiles(id) on delete set null default auth.uid(),
  kind       text not null default 'genel' check (kind in ('kurumsal','import','upgrade','genel')),
  units      int,
  name       text not null default '',
  email      text not null default '',
  phone      text not null default '',
  message    text not null default '' check (length(message) <= 4000),
  status     text not null default 'open' check (status in ('open','done')),
  created_at timestamptz not null default now()
);
alter table public.support_requests enable row level security;
drop policy if exists support_insert on public.support_requests;
drop policy if exists support_read on public.support_requests;
drop policy if exists support_admin on public.support_requests;
create policy support_insert on public.support_requests for insert to authenticated
  with check (user_id = auth.uid() and status = 'open');
create policy support_read on public.support_requests for select to authenticated
  using (user_id = auth.uid() or public.is_admin());
create policy support_admin on public.support_requests for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

create or replace function public.audit_support()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.is_admin() and new.status is distinct from old.status then
    perform public.audit(case when new.status = 'done' then 'support.done' else 'support.open' end, new.id::text, jsonb_build_object('kind', new.kind));
  end if;
  return new;
end $$;
drop trigger if exists audit_support on public.support_requests;
create trigger audit_support after update on public.support_requests for each row execute function public.audit_support();

-- ---- Paketler ve mülk sınırı ----------------------------------------
-- Paket: subscriptions.product_id 'tek' | 'bes' | 'kurumsal' (mağaza ürün kimliği bu sözcükleri içerebilir).
-- Yöneticinin elle verdiği paket store = 'admin' olarak yazılır.
create or replace function public.plan_of(product text)
returns text language sql immutable as $$
  select case when product ~* 'kurumsal' then 'kurumsal' when product ~* '(^|[._-])bes' then 'bes'
              when product ~* '(^|[._-])tek' then 'tek' else 'pro' end
$$;
create or replace function public.plan_units(plan text)
returns int language sql immutable as $$
  select case plan when 'tek' then 1 when 'bes' then 5 when 'trial' then 5 else null end
$$;

create or replace function public.access_state(uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  p public.profiles;
  s public.subscriptions;
  subscribed boolean;
  trial_end timestamptz;
  plan text;
begin
  select * into p from public.profiles where id = uid;
  if p.id is null then return jsonb_build_object('access', false); end if;
  select * into s from public.subscriptions where user_id = uid;
  subscribed := s.user_id is not null and s.active and (s.expires_at is null or s.expires_at > now());
  trial_end := p.created_at + make_interval(days => public.trial_days() + coalesce(p.extra_trial_days, 0));
  plan := case when subscribed then public.plan_of(s.product_id) when now() < trial_end then 'trial' else null end;
  return jsonb_build_object(
    'role', p.role,
    -- Etkin bir kurumun yöneticisi kurumun sözleşmesiyle erişir (16. bölüm).
    'access', p.role in ('tenant','team') or subscribed or now() < trial_end
              or exists (select 1 from public.org_members m join public.organizations o on o.id = m.org_id
                         where m.user_id = uid and o.status = 'active' and (o.contract_until is null or o.contract_until >= current_date)),
    'subscribed', subscribed,
    'inTrial', not subscribed and now() < trial_end,
    'trialEnds', trial_end,
    'trialDays', public.trial_days(),
    'plan', plan,
    'units', public.plan_units(plan),
    'expiresAt', s.expires_at,
    'store', s.store,
    'productId', s.product_id,
    'willRenew', coalesce(s.will_renew, false),
    'billingIssue', coalesce(s.billing_issue, false)
  );
end $$;

/** Paket sınırı: mülk sahibinin mülk sayısı paketindeki sınırı aşamaz. */
create or replace function public.guard_unit_limit()
returns trigger language plpgsql security definer set search_path = public as $$
declare lim int;
begin
  if auth.uid() is null or public.is_admin() then return new; end if;
  lim := (public.access_state(new.owner_id) ->> 'units')::int;
  if lim is not null and (select count(*) from public.properties where owner_id = new.owner_id) >= lim then
    raise exception 'Paket sınırı: en fazla % mülk', lim using errcode = 'EV403';
  end if;
  return new;
end $$;
drop trigger if exists guard_unit_limit on public.properties;
create trigger guard_unit_limit before insert on public.properties for each row execute function public.guard_unit_limit();

-- ---- Toplu içe aktarma ----------------------------------------------
/** items: [{line, update_id, name, addr, type, area, rent, due_day, aidat, aidat_payer, deposit, deposit_kind,
             start_date, contract_end, dask, stopaj, company, tenant_name, tenant_phone, tenant_email}]
    Tek işlemde eklenir; bir satır hata verirse hiçbiri kaydedilmez. Kiracı bilgisi olan yeni mülk için davet kodu döner. */
create or replace function public.import_properties(items jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  it jsonb; pid text; new_code text; res jsonb := '[]'::jsonb; has_tenant boolean;
begin
  if (select role from public.profiles where id = auth.uid()) <> 'landlord' then
    raise exception 'Toplu içe aktarma mülk sahipleri içindir' using errcode = '42501';
  end if;
  if jsonb_array_length(items) > 50 then raise exception 'Tek seferde en fazla 50 mülk aktarılabilir' using errcode = '22023'; end if;
  for it in select * from jsonb_array_elements(items) loop
    new_code := null;
    has_tenant := coalesce(it ->> 'tenant_name', '') <> '' or coalesce(it ->> 'tenant_phone', '') <> '' or coalesce(it ->> 'tenant_email', '') <> '';
    if coalesce(it ->> 'update_id', '') <> '' then
      pid := it ->> 'update_id';
      if not public.is_owner(pid) then raise exception 'Güncellenecek mülk bulunamadı' using errcode = '42501'; end if;
      update public.properties set
        addr = coalesce(nullif(it ->> 'addr', ''), addr), prop_type = coalesce(it ->> 'type', prop_type),
        area = coalesce((it ->> 'area')::numeric, area), rent = coalesce((it ->> 'rent')::numeric, rent),
        due_day = coalesce((it ->> 'due_day')::int, due_day), aidat = coalesce((it ->> 'aidat')::numeric, aidat),
        aidat_payer = coalesce(it ->> 'aidat_payer', aidat_payer), deposit = coalesce((it ->> 'deposit')::numeric, deposit),
        deposit_kind = coalesce(it ->> 'deposit_kind', deposit_kind), start_date = coalesce((it ->> 'start_date')::date, start_date),
        contract_end = coalesce((it ->> 'contract_end')::date, contract_end), dask = coalesce((it ->> 'dask')::date, dask),
        stopaj = coalesce((it ->> 'stopaj')::boolean, stopaj), company = coalesce(it -> 'company', company)
      where id = pid;
    else
      insert into public.properties (owner_id, name, addr, prop_type, area, rent, due_day, aidat, aidat_payer, deposit, deposit_kind,
                                     start_date, contract_end, dask, stopaj, company)
      values (auth.uid(), it ->> 'name', coalesce(it ->> 'addr', ''), coalesce(it ->> 'type', 'Konut'), (it ->> 'area')::numeric,
              coalesce((it ->> 'rent')::numeric, 0), coalesce((it ->> 'due_day')::int, 1), coalesce((it ->> 'aidat')::numeric, 0),
              coalesce(it ->> 'aidat_payer', 'Kiracı'), coalesce((it ->> 'deposit')::numeric, 0), coalesce(it ->> 'deposit_kind', 'Nakit'),
              coalesce((it ->> 'start_date')::date, current_date), coalesce((it ->> 'contract_end')::date, (current_date + interval '1 year')::date),
              (it ->> 'dask')::date, coalesce((it ->> 'stopaj')::boolean, false),
              case when jsonb_typeof(it -> 'company') = 'object' then it -> 'company' end)
      returning id into pid;
      if has_tenant then
        insert into public.invites (property_id, name, email, phone, created_by)
        values (pid, coalesce(it ->> 'tenant_name', ''), coalesce(it ->> 'tenant_email', ''), coalesce(it ->> 'tenant_phone', ''), auth.uid())
        returning invites.code into new_code;
      end if;
    end if;
    res := res || jsonb_build_object('id', pid, 'line', it -> 'line', 'name', it ->> 'name', 'code', new_code,
                                     'phone', coalesce(it ->> 'tenant_phone', ''), 'tenant', coalesce(it ->> 'tenant_name', ''));
  end loop;
  return res;
end $$;
grant execute on function public.import_properties(jsonb) to authenticated;

-- ---- Yönetici: göstergeler, abonelikler, deneme ve paket ------------
create or replace function public.admin_kpis(days int default 30)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  d int := least(greatest(days, 1), 365);
  res jsonb;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  with owners as (
    select p.id, public.access_state(p.id) a,
           exists (select 1 from public.activity x where x.actor = p.id and x.at > now() - interval '30 days') active
    from public.profiles p where p.role = 'landlord'
  )
  select jsonb_build_object(
    'days', d,
    'users', (select jsonb_build_object('total', count(*), 'landlords', count(*) filter (where role = 'landlord'),
                                        'tenants', count(*) filter (where role = 'tenant'), 'team', count(*) filter (where role = 'team'))
              from public.profiles),
    'signups', jsonb_build_object(
       'period', (select count(*) from public.profiles where created_at > now() - make_interval(0, 0, 0, d)),
       'prev', (select count(*) from public.profiles where created_at <= now() - make_interval(0, 0, 0, d)
                                                       and created_at > now() - make_interval(0, 0, 0, 2 * d))),
    'owners', (select jsonb_build_object('total', count(*),
                 'paying', count(*) filter (where (a ->> 'subscribed')::boolean),
                 'trial', count(*) filter (where (a ->> 'inTrial')::boolean),
                 'expiring', count(*) filter (where (a ->> 'inTrial')::boolean and (a ->> 'trialEnds')::timestamptz < now() + interval '7 days'),
                 'active', count(*) filter (where active),
                 'lapsed', count(*) filter (where not (a ->> 'access')::boolean)) from owners),
    'plans', (select coalesce(jsonb_object_agg(plan, n), '{}'::jsonb) from
               (select a ->> 'plan' plan, count(*) n from owners where (a ->> 'subscribed')::boolean group by 1) x),
    'billingIssues', (select count(*) from public.subscriptions where billing_issue),
    'cancelling', (select count(*) from public.subscriptions where active and not will_renew and store <> 'admin'),
    'units', jsonb_build_object('total', (select count(*) from public.properties),
                                'connected', (select count(distinct property_id) from public.memberships where role = 'tenant')),
    'rent', jsonb_build_object(
       'month', (select coalesce(sum(amount), 0) from public.payments where kind = 'kira' and status in ('approved','partial') and month = to_char(now(), 'YYYY-MM')),
       'prevMonth', (select coalesce(sum(amount), 0) from public.payments where kind = 'kira' and status in ('approved','partial') and month = to_char(now() - interval '1 month', 'YYYY-MM'))),
    'supportOpen', (select count(*) from public.support_requests where status = 'open'),
    -- Aktivasyon hunisi: mülk sahibi → mülk ekledi → kiracı bağlandı → onaylı ödeme aldı.
    'funnel', (select jsonb_build_object(
       'owners', count(*),
       'withProperty', count(*) filter (where exists (select 1 from public.properties pr where pr.owner_id = o.id)),
       'withTenant', count(*) filter (where exists (select 1 from public.properties pr join public.memberships m on m.property_id = pr.id
                                                     where pr.owner_id = o.id and m.role = 'tenant')),
       'withPayment', count(*) filter (where exists (select 1 from public.properties pr join public.payments pa on pa.property_id = pr.id
                                                      where pr.owner_id = o.id and pa.status in ('approved','partial'))))
       from public.profiles o where o.role = 'landlord'),
    -- Etkin kullanıcı: son 7 / 30 günde en az bir işlem yapan (mülk sahibi, kiracı, ekip).
    'activeUsers', jsonb_build_object(
       'week', (select count(distinct actor) from public.activity where at > now() - interval '7 days'),
       'month', (select count(distinct actor) from public.activity where at > now() - interval '30 days')),
    -- Kiracı davetleri: dönemde oluşturulan ve kabul edilen.
    'invites', jsonb_build_object(
       'created', (select count(*) from public.invites where role = 'tenant' and created_at > now() - make_interval(0, 0, 0, d)),
       'accepted', (select count(*) from public.invites where role = 'tenant' and accepted_at > now() - make_interval(0, 0, 0, d))),
    -- Arıza / tadilat talepleri.
    'requests', jsonb_build_object(
       'open', (select count(*) from public.requests where status < 3),
       'done', (select count(*) from public.requests where status = 3),
       'period', (select count(*) from public.requests where req_date > current_date - d)),
    -- Geçen ayın ödemeleri: vadesinde (ödeme günü ≤ vade günü) ya da geç.
    'punctuality', (select jsonb_build_object(
       'onTime', count(*) filter (where pa.paid_on <= make_date(split_part(pa.month, '-', 1)::int, split_part(pa.month, '-', 2)::int, least(greatest(pr.due_day, 1), 28))),
       'late', count(*) filter (where pa.paid_on > make_date(split_part(pa.month, '-', 1)::int, split_part(pa.month, '-', 2)::int, least(greatest(pr.due_day, 1), 28))))
       from public.payments pa join public.properties pr on pr.id = pa.property_id
       where pa.kind = 'kira' and pa.status in ('approved','partial') and pa.paid_on is not null and pa.month = to_char(now() - interval '1 month', 'YYYY-MM')),
    'series', (select coalesce(jsonb_agg(jsonb_build_object('d', g::date,
                 'landlords', (select count(*) from public.profiles where role = 'landlord' and created_at::date = g::date),
                 'tenants', (select count(*) from public.profiles where role <> 'landlord' and created_at::date = g::date)) order by g), '[]'::jsonb)
               from generate_series(current_date - (d - 1), current_date, interval '1 day') g)
  ) into res;
  return res;
end $$;
grant execute on function public.admin_kpis(int) to authenticated;

-- choice: satın alma sayfasında seçilen paket, mülk adedi ve dönem (ödeme sistemi bağlanmadan önce kayıt olanlar için).
drop function if exists public.admin_subscriptions();
create or replace function public.admin_subscriptions()
returns table (id uuid, name text, email text, created_at timestamptz, subscribed boolean, in_trial boolean, trial_ends timestamptz,
               extra_days int, plan text, store text, expires_at timestamptz, will_renew boolean, billing_issue boolean,
               banned boolean, units bigint, tenants bigint, choice jsonb)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return query
    select p.id, p.name, u.email::text, p.created_at,
           (a ->> 'subscribed')::boolean, (a ->> 'inTrial')::boolean, (a ->> 'trialEnds')::timestamptz,
           p.extra_trial_days, a ->> 'plan', s.store, s.expires_at, coalesce(s.will_renew, false), coalesce(s.billing_issue, false),
           exists (select 1 from public.bans b where b.user_id = p.id),
           (select count(*) from public.properties pr where pr.owner_id = p.id),
           (select count(*) from public.memberships m join public.properties pr on pr.id = m.property_id
             where pr.owner_id = p.id and m.role = 'tenant'),
           p.settings -> 'planChoice'
    from public.profiles p
    cross join lateral (select public.access_state(p.id) a) st
    left join auth.users u on u.id = p.id
    left join public.subscriptions s on s.user_id = p.id
    where p.role = 'landlord'
    order by p.created_at desc;
end $$;
grant execute on function public.admin_subscriptions() to authenticated;

create or replace function public.admin_extend_trial(uid uuid, add_days int, why text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if add_days not between 1 and 90 then raise exception 'Uzatma 1 ile 90 gün arasında olmalı' using errcode = '22023'; end if;
  if (select role from public.profiles where id = uid) <> 'landlord' then
    raise exception 'Deneme yalnızca mülk sahipleri için uzatılır' using errcode = '22023';
  end if;
  update public.profiles set extra_trial_days = extra_trial_days + add_days where id = uid;
  perform public.audit('trial.extend', uid::text, jsonb_build_object('days', add_days, 'reason', why));
end $$;
grant execute on function public.admin_extend_trial(uuid, int, text) to authenticated;

/** Paket ver (plan: tek | bes | kurumsal) ya da kaldır (plan boş). until boşsa süresiz. */
create or replace function public.admin_set_plan(uid uuid, plan text, until timestamptz, why text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if coalesce(plan, '') = '' then
    delete from public.subscriptions where user_id = uid and store = 'admin';
  elsif plan not in ('tek','bes','kurumsal') then
    raise exception 'Geçersiz paket' using errcode = '22023';
  else
    insert into public.subscriptions (user_id, entitlement, product_id, store, expires_at, active, will_renew, updated_at)
    values (uid, 'pro', plan, 'admin', until, true, false, now())
    on conflict (user_id) do update set product_id = excluded.product_id, store = 'admin', expires_at = excluded.expires_at,
      active = true, will_renew = false, billing_issue = false, updated_at = now();
  end if;
  perform public.audit('plan.set', uid::text, jsonb_build_object('plan', nullif(plan, ''), 'until', until, 'reason', why));
end $$;
grant execute on function public.admin_set_plan(uuid, text, timestamptz, text) to authenticated;

do $$
begin
  execute 'drop policy if exists not_banned on public.team_members';
  execute 'create policy not_banned on public.team_members as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned())';
  execute 'drop policy if exists not_banned on public.support_requests';
  execute 'create policy not_banned on public.support_requests as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned())';
end $$;

-- ---------------------------------------------------------------------
-- 13. Aylık ve yıllık rapor e-postası (Kurumsal)
-- ---------------------------------------------------------------------
-- `report` Edge Function'ı her ayın 1'inde (ve 1 Ocak'ta yıllık) bu iki fonksiyonu
-- service_role ile çağırır; uygulama kullanıcıları çağıramaz.

/** Raporu alacak mülk sahipleri: Kurumsal (ya da deneme) paketinde ve ayarı kapatmamış olanlar. */
create or replace function public.report_recipients(period text)
returns table (user_id uuid, email text, name text, lang text)
language sql stable security definer set search_path = public as $$
  select p.id, u.email::text, p.name, p.lang
    from public.profiles p join auth.users u on u.id = p.id
   where p.role = 'landlord'
     and not exists (select 1 from public.bans b where b.user_id = p.id)
     and (public.access_state(p.id) ->> 'plan') in ('kurumsal', 'pro', 'trial')
     and coalesce((p.settings ->> case when period = 'year' then 'reportYearly' else 'reportMonthly' end)::boolean, true)
     and exists (select 1 from public.properties x where x.owner_id = p.id)
$$;

/** Bir mülk sahibinin dönem özeti. period: 'month' (ref'in ayı) | 'year' (ref'in yılı). */
create or replace function public.owner_report(uid uuid, period text, ref date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  d0 date := case when period = 'year' then date_trunc('year', ref)::date else date_trunc('month', ref)::date end;
  d1 date := case when period = 'year' then (date_trunc('year', ref) + interval '1 year')::date else (date_trunc('month', ref) + interval '1 month')::date end;
  months text[];
  props jsonb;
begin
  select array_agg(to_char(m, 'YYYY-MM')) into months from generate_series(d0, d1 - 1, interval '1 month') m;
  with pr as (
    select p.*,
           -- Dönemde kiralı olduğu ay sayısı: sözleşme aralığıyla kesişen aylar.
           (select count(*) from unnest(months) mm where to_date(mm, 'YYYY-MM') >= date_trunc('month', p.start_date)
                                                   and to_date(mm, 'YYYY-MM') <= p.contract_end) as active_months,
           exists (select 1 from public.memberships m where m.property_id = p.id and m.role = 'tenant') as has_tenant
      from public.properties p where p.owner_id = uid
  ), pay as (
    select pr.id, coalesce(sum(y.amount) filter (where y.status in ('approved', 'partial')), 0) as collected,
           count(*) filter (where y.status = 'approved') as paid_months
      from pr left join public.payments y on y.property_id = pr.id and y.month = any (months) and y.kind = 'kira'
     group by pr.id
  ), exp as (
    select pr.id, coalesce(sum(e.amount), 0) as spent
      from pr left join public.expenses e on e.property_id = pr.id and e.spent_on >= d0 and e.spent_on < d1
     group by pr.id
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'name', pr.name, 'rent', pr.rent, 'expected', pr.rent * pr.active_months,
           'collected', pay.collected, 'spent', exp.spent, 'paidMonths', pay.paid_months,
           'activeMonths', pr.active_months, 'hasTenant', pr.has_tenant, 'contractEnd', pr.contract_end)
         order by pr.name), '[]'::jsonb)
    into props
    from pr join pay on pay.id = pr.id join exp on exp.id = pr.id;

  return jsonb_build_object(
    'period', period, 'from', d0, 'to', d1 - 1,
    'properties', props,
    'units', jsonb_array_length(props),
    'occupied', (select count(*) from jsonb_array_elements(props) x where (x ->> 'hasTenant')::boolean),
    'expected', (select coalesce(sum((x ->> 'expected')::numeric), 0) from jsonb_array_elements(props) x),
    'collected', (select coalesce(sum((x ->> 'collected')::numeric), 0) from jsonb_array_elements(props) x),
    'spent', (select coalesce(sum((x ->> 'spent')::numeric), 0) from jsonb_array_elements(props) x),
    'requests', jsonb_build_object(
      'opened', (select count(*) from public.requests r join public.properties p on p.id = r.property_id
                  where p.owner_id = uid and r.req_date >= d0 and r.req_date < d1),
      'done', (select count(*) from public.requests r join public.properties p on p.id = r.property_id
                where p.owner_id = uid and r.status = 3 and r.updated_at >= d0 and r.updated_at < d1),
      'open', (select count(*) from public.requests r join public.properties p on p.id = r.property_id
                where p.owner_id = uid and r.status < 3)),
    'renewals', (select count(*) from public.properties p where p.owner_id = uid
                   and p.contract_end >= d1 and p.contract_end < d1 + 90)
  );
end $$;

revoke execute on function public.report_recipients(text) from public, anon, authenticated;
revoke execute on function public.owner_report(uuid, text, date) from public, anon, authenticated;
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.report_recipients(text) to service_role;
    grant execute on function public.owner_report(uuid, text, date) to service_role;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 14. Kurumsal paket başvuru formu (sitedeki "Bize ulaşın")
-- ---------------------------------------------------------------------
-- Başvurular "Bize ulaş" talepleriyle aynı tabloya düşer (yönetici paneli → Talepler).
-- Oturumsuz ziyaretçi de gönderebilir; doğrudan tablo yetkisi yok, yalnız submit_lead işlevi yazar.
-- info@anahtar.io'ya e-posta: supabase/functions/lead-mail (Database Webhook, support_requests INSERT).
alter table public.support_requests add column if not exists company text not null default '' check (length(company) <= 160);
alter table public.support_requests add column if not exists details jsonb not null default '{}'::jsonb;
alter table public.support_requests add column if not exists source  text not null default 'app' check (source in ('app','web'));

create or replace function public.submit_lead(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  nm text := btrim(coalesce(p ->> 'name', ''));
  em text := lower(btrim(coalesce(p ->> 'email', '')));
  ph text := btrim(coalesce(p ->> 'phone', ''));
  co text := btrim(coalesce(p ->> 'company', ''));
  msg text := btrim(coalesce(p ->> 'message', ''));
  units int;
  types jsonb := coalesce(p -> 'types', '[]'::jsonb);
  rid uuid;
begin
  if length(nm) not between 2 and 120 then raise exception 'Adını yaz.' using errcode = '22023'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(em) > 200 then raise exception 'Geçerli bir e-posta adresi yaz.' using errcode = '22023'; end if;
  if length(ph) > 30 or length(co) > 160 or length(msg) > 4000 then raise exception 'Alanlardan biri çok uzun.' using errcode = '22023'; end if;
  if coalesce((p ->> 'consent')::boolean, false) is not true then raise exception 'Aydınlatma metnini onayla.' using errcode = '22023'; end if;
  begin units := nullif(p ->> 'units', '')::int; exception when others then units := null; end;
  if units is not null and (units < 0 or units > 1000000) then units := null; end if;
  if jsonb_typeof(types) <> 'array' or exists (select 1 from jsonb_array_elements_text(types) x where x not in ('Konut','Ofis','Mağaza','Depo','Arsa','Diğer')) then
    types := '[]'::jsonb;
  end if;
  -- Kötüye kullanım sınırı: aynı adresten saatte en fazla 3, sistem genelinde 10 dakikada en fazla 30 başvuru.
  if (select count(*) from public.support_requests where source = 'web' and email = em and created_at > now() - interval '1 hour') >= 3
     or (select count(*) from public.support_requests where source = 'web' and created_at > now() - interval '10 minutes') >= 30 then
    raise exception 'Çok sık başvuru. Biraz sonra yeniden dene.' using errcode = '54000';
  end if;
  insert into public.support_requests (user_id, kind, units, name, email, phone, message, company, source, details)
  values (auth.uid(), 'kurumsal', units, nm, em, ph, msg, co, 'web', jsonb_build_object(
    'types', types,
    'role', left(coalesce(p ->> 'role', ''), 60),
    'city', left(coalesce(p ->> 'city', ''), 80),
    'timeline', left(coalesce(p ->> 'timeline', ''), 60)))
  returning id into rid;
  return rid;
end $$;
grant execute on function public.submit_lead(jsonb) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 15. Yasal kira artış oranı (TÜFE 12 aylık ortalamalara göre değişim)
-- ---------------------------------------------------------------------
-- month: verinin ait olduğu ay (TÜİK bülteni bir sonraki ayın başında açıklanır). Herkese açık veridir:
-- sitedeki /kira-artis-hesaplama sayfası oturumsuz okur. Yazma: tufe-sync fonksiyonu (service_role) ya da yönetici.
create table if not exists public.cpi_rates (
  month      text primary key check (month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  avg12      numeric(7,2) not null check (avg12 > -100 and avg12 < 1000),
  source     text not null default 'manual' check (source in ('manual','evds')),
  updated_at timestamptz not null default now()
);
alter table public.cpi_rates enable row level security;
drop policy if exists cpi_read on public.cpi_rates;
create policy cpi_read on public.cpi_rates for select to anon, authenticated using (true);
grant select on public.cpi_rates to anon, authenticated;
revoke insert, update, delete on public.cpi_rates from anon, authenticated;

/** Yönetici: bir ayın oranını girer ya da düzeltir (boş oran satırı siler). */
create or replace function public.admin_set_cpi(m text, rate numeric)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if rate is null then
    delete from public.cpi_rates where month = m;
  else
    insert into public.cpi_rates (month, avg12, source, updated_at) values (m, round(rate, 2), 'manual', now())
    on conflict (month) do update set avg12 = excluded.avg12, source = 'manual', updated_at = now();
  end if;
  perform public.audit('cpi.set', m, jsonb_build_object('rate', rate));
end $$;
grant execute on function public.admin_set_cpi(text, numeric) to authenticated;

-- ---------------------------------------------------------------------
-- 16. Kurumlar (kurumsal müşteri hesabı) — yol planı Faz 0
-- ---------------------------------------------------------------------
-- Kurum: site yönetimi, AVM, GYO, depo, emlak ofisi, aile ofisi gibi kurumsal müşteri.
-- Bireysel kullanıcılar kurum kullanmaz (properties.org_id boş kalır); onlar için hiçbir şey değişmez.
-- Bir kurumun tek bir master yöneticisi vardır; diğer yöneticilerin yetkisi kurumun rollerinden gelir.
-- Roller ve yetkileri master yönetici düzenler. Kurumu ve master yöneticiyi anahtar yöneticisi açar.
-- Yetki ve modül listeleri uygulamadaki domain/org.js ile aynıdır.

create table if not exists public.organizations (
  id             uuid primary key default gen_random_uuid(),
  name           text not null check (length(btrim(name)) between 2 and 160),
  sector         text not null check (sector in ('site','avm','gyo','depo','emlak','family','diger')),
  modules        text[] not null default '{}',
  status         text not null default 'active' check (status in ('active','paused')),
  units          int check (units is null or units between 1 and 1000000),
  contract_until date,
  billing        jsonb not null default '{}'::jsonb,
  note           text not null default '' check (length(note) <= 4000),
  lead_id        uuid references public.support_requests(id) on delete set null,
  created_by     uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

create table if not exists public.org_roles (
  id         uuid primary key default gen_random_uuid(),
  org_id     uuid not null references public.organizations(id) on delete cascade,
  name       text not null check (length(btrim(name)) between 1 and 60),
  perms      text[] not null default '{}',
  position   int not null default 0,
  created_at timestamptz not null default now(),
  unique (org_id, name)
);

create table if not exists public.org_members (
  org_id     uuid not null references public.organizations(id) on delete cascade,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  role_id    uuid references public.org_roles(id) on delete set null,
  is_master  boolean not null default false,
  created_at timestamptz not null default now(),
  primary key (org_id, user_id)
);
create unique index if not exists org_members_one_master on public.org_members (org_id) where is_master;
create index if not exists org_members_user on public.org_members (user_id);

create table if not exists public.org_invites (
  code        text primary key default ('K' || upper(substr(md5(gen_random_uuid()::text), 1, 7))),
  org_id      uuid not null references public.organizations(id) on delete cascade,
  role_id     uuid references public.org_roles(id) on delete cascade,
  master      boolean not null default false,
  email       text not null default '',
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '14 days',
  accepted_by uuid references public.profiles(id) on delete set null,
  accepted_at timestamptz
);

-- Birim kuruma bağlıysa org_id dolu (Faz 2'de site/blok/daire burada kurulacak).
alter table public.properties add column if not exists org_id uuid references public.organizations(id) on delete set null;
create index if not exists properties_org on public.properties (org_id);

/** Yetki kataloğu (domain/org.js → PERMS). */
create or replace function public.org_perm_list()
returns text[] language sql immutable as $$
  select array['org.settings','org.members','units.manage','residents.manage','charges.manage','payments.approve',
               'expenses.manage','requests.manage','announce','documents.manage','reports.view']
$$;

/** Modül kataloğu (domain/org.js → MODULES) ve sektöre göre varsayılan modüller. */
create or replace function public.org_module_list()
returns text[] language sql immutable as $$
  select array['kira','aidat','gider_dagitim','duyuru','ciro_kira','ortak_gider','endeksleme','doluluk','onay_akisi','rapor','api']
$$;
create or replace function public.sector_modules(sec text)
returns text[] language sql immutable as $$
  select case sec
    when 'site'   then array['aidat','gider_dagitim','duyuru','rapor']
    when 'avm'    then array['kira','ortak_gider','ciro_kira','doluluk','rapor']
    when 'depo'   then array['kira','ortak_gider','endeksleme','rapor']
    when 'gyo'    then array['kira','ortak_gider','doluluk','onay_akisi','rapor','api']
    else array['kira','rapor'] end
$$;

create or replace function public.is_org_member(oid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.org_members where org_id = oid and user_id = auth.uid())
$$;
create or replace function public.is_org_master(oid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.org_members where org_id = oid and user_id = auth.uid() and is_master)
$$;

/** Kurumda bu yetki var mı? Master her şeyi yapar; diğerleri rolünün yetkileriyle. Askıdaki kurumda kimse yazamaz. */
create or replace function public.org_can(oid uuid, perm text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.org_members m
    join public.organizations o on o.id = m.org_id and o.status = 'active'
    left join public.org_roles r on r.id = m.role_id
    where m.org_id = oid and m.user_id = auth.uid() and not public.is_banned()
      and (m.is_master or perm = any(coalesce(r.perms, '{}'))))
$$;
grant execute on function public.is_org_member(uuid), public.is_org_master(uuid), public.org_can(uuid, text) to authenticated;

alter table public.organizations enable row level security;
alter table public.org_roles     enable row level security;
alter table public.org_members   enable row level security;
alter table public.org_invites   enable row level security;
drop policy if exists org_read on public.organizations;
create policy org_read on public.organizations for select to authenticated using (public.is_org_member(id) or public.is_admin());
drop policy if exists org_roles_read on public.org_roles;
create policy org_roles_read on public.org_roles for select to authenticated using (public.is_org_member(org_id) or public.is_admin());
drop policy if exists org_members_read on public.org_members;
create policy org_members_read on public.org_members for select to authenticated using (public.is_org_member(org_id) or public.is_admin());
drop policy if exists org_invites_read on public.org_invites;
create policy org_invites_read on public.org_invites for select to authenticated
  using (public.org_can(org_id, 'org.members') or public.is_admin());
-- Yazma yalnızca aşağıdaki işlevlerle (yetki ve tutarlılık denetimi orada).
revoke insert, update, delete on public.organizations, public.org_roles, public.org_members, public.org_invites from anon, authenticated;

/** Yeni kurumun hazır rolleri (master sonradan düzenler). */
create or replace function public.org_seed_roles(oid uuid, sec text)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into public.org_roles (org_id, name, perms, position)
  select oid, x.n, x.p, x.i from (values
    (case when sec = 'site' then 'Muhasebe' else 'Muhasebe ve finans' end,
       array['charges.manage','payments.approve','expenses.manage','reports.view'], 1),
    (case when sec = 'site' then 'Teknik ekip' else 'Operasyon ve teknik' end,
       array['requests.manage','documents.manage','units.manage'], 2),
    (case when sec = 'site' then 'Güvenlik ve resepsiyon' else 'Kiracı ilişkileri' end,
       array['requests.manage','announce','residents.manage'], 3),
    (case when sec = 'site' then 'Yönetim kurulu' else 'Salt okunur' end,
       array['reports.view'], 4)
  ) as x(n, p, i)
  on conflict (org_id, name) do nothing;
end $$;
revoke execute on function public.org_seed_roles(uuid, text) from public, anon, authenticated;

/** Oturumdaki kişinin kurumları: kurum bilgisi, master mı, rolü ve yetkileri. */
create or replace function public.my_orgs()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', o.id, 'name', o.name, 'sector', o.sector, 'modules', to_jsonb(o.modules), 'status', o.status, 'units', o.units,
    'master', m.is_master, 'role', case when r.id is null then null else jsonb_build_object('id', r.id, 'name', r.name) end,
    'perms', to_jsonb(case when m.is_master then public.org_perm_list() else coalesce(r.perms, '{}') end)
  ) order by o.name), '[]'::jsonb)
  from public.org_members m join public.organizations o on o.id = m.org_id left join public.org_roles r on r.id = m.role_id
  where m.user_id = auth.uid()
$$;
grant execute on function public.my_orgs() to authenticated;

/** Kurum ayrıntısı: roller, yöneticiler; yönetici ekleme yetkisi olana açık davetler. */
create or replace function public.org_detail(oid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare o public.organizations;
begin
  if not (public.is_org_member(oid) or public.is_admin()) then raise exception 'Bu kurumda yetkin yok' using errcode = '42501'; end if;
  select * into o from public.organizations where id = oid;
  return jsonb_build_object(
    'org', to_jsonb(o) - 'note' - 'billing' - 'lead_id' || case when public.is_admin() or public.org_can(oid, 'org.settings')
                                                           then jsonb_build_object('billing', o.billing) else '{}'::jsonb end,
    'roles', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'name', r.name, 'perms', to_jsonb(r.perms),
                         'count', (select count(*) from public.org_members x where x.role_id = r.id)) order by r.position, r.name)
                       from public.org_roles r where r.org_id = oid), '[]'::jsonb),
    'members', coalesce((select jsonb_agg(jsonb_build_object('user_id', m.user_id, 'name', p.name, 'email', u.email,
                           'role_id', m.role_id, 'master', m.is_master, 'since', m.created_at) order by m.is_master desc, p.name)
                         from public.org_members m join public.profiles p on p.id = m.user_id left join auth.users u on u.id = m.user_id
                         where m.org_id = oid), '[]'::jsonb),
    'invites', case when public.is_admin() or public.org_can(oid, 'org.members') then
                 coalesce((select jsonb_agg(jsonb_build_object('code', i.code, 'role_id', i.role_id, 'master', i.master, 'email', i.email,
                             'expires_at', i.expires_at) order by i.created_at desc)
                           from public.org_invites i where i.org_id = oid and i.accepted_by is null and i.expires_at > now()), '[]'::jsonb)
               else '[]'::jsonb end);
end $$;
grant execute on function public.org_detail(uuid) to authenticated;

/** Rol ekler ya da düzenler (yalnızca master ya da anahtar yöneticisi). */
create or replace function public.org_role_save(oid uuid, rid uuid, nm text, perms text[])
returns uuid language plpgsql security definer set search_path = public as $$
declare out_id uuid;
begin
  if not (public.is_org_master(oid) and public.org_can(oid, 'org.members') or public.is_admin()) then
    raise exception 'Rolleri yalnızca master yönetici düzenler' using errcode = '42501';
  end if;
  nm := btrim(coalesce(nm, ''));
  if length(nm) not between 1 and 60 then raise exception 'Rol adını yaz' using errcode = '22023'; end if;
  if exists (select 1 from unnest(coalesce(perms, '{}')) x where x <> all(public.org_perm_list())) then
    raise exception 'Geçersiz yetki' using errcode = '22023';
  end if;
  perms := array(select distinct x from unnest(coalesce(perms, '{}')) x order by 1);
  if exists (select 1 from public.org_roles where org_id = oid and lower(name) = lower(nm) and id is distinct from rid) then
    raise exception 'Bu adla bir rol var' using errcode = '23505';
  end if;
  if rid is null then
    insert into public.org_roles (org_id, name, perms, position)
    values (oid, nm, perms, coalesce((select max(position) from public.org_roles where org_id = oid), 0) + 1)
    returning id into out_id;
  else
    update public.org_roles set name = nm, perms = org_role_save.perms where id = rid and org_id = oid returning id into out_id;
    if out_id is null then raise exception 'Rol bulunamadı' using errcode = 'P0002'; end if;
  end if;
  if public.is_admin() then perform public.audit('org.role', oid::text, jsonb_build_object('role', nm, 'perms', perms)); end if;
  return out_id;
end $$;
grant execute on function public.org_role_save(uuid, uuid, text, text[]) to authenticated;

create or replace function public.org_role_delete(rid uuid)
returns void language plpgsql security definer set search_path = public as $$
declare oid uuid := (select org_id from public.org_roles where id = rid);
begin
  if oid is null then raise exception 'Rol bulunamadı' using errcode = 'P0002'; end if;
  if not (public.is_org_master(oid) and public.org_can(oid, 'org.members') or public.is_admin()) then
    raise exception 'Rolleri yalnızca master yönetici düzenler' using errcode = '42501';
  end if;
  delete from public.org_roles where id = rid;   -- bu roldeki yöneticiler rolsüz (yetkisiz) kalır
end $$;
grant execute on function public.org_role_delete(uuid) to authenticated;

/** Yönetici davet kodu üretir. Rol verilmezse yetkisiz katılır; master daveti yalnızca anahtar yöneticisi üretir. */
create or replace function public.org_invite_create(oid uuid, rid uuid, mail text default '')
returns text language plpgsql security definer set search_path = public as $$
declare c text;
begin
  if not (public.org_can(oid, 'org.members') or public.is_admin()) then
    raise exception 'Yönetici davet etme yetkin yok' using errcode = '42501';
  end if;
  if rid is not null and not exists (select 1 from public.org_roles where id = rid and org_id = oid) then
    raise exception 'Rol bu kuruma ait değil' using errcode = '22023';
  end if;
  insert into public.org_invites (org_id, role_id, email) values (oid, rid, left(lower(btrim(coalesce(mail, ''))), 200))
  returning code into c;
  return c;
end $$;
grant execute on function public.org_invite_create(uuid, uuid, text) to authenticated;

create or replace function public.org_invite_delete(c text)
returns void language plpgsql security definer set search_path = public as $$
declare oid uuid := (select org_id from public.org_invites where code = c);
begin
  if oid is null then return; end if;
  if not (public.org_can(oid, 'org.members') or public.is_admin()) then raise exception 'Yetki yok' using errcode = '42501'; end if;
  delete from public.org_invites where code = c;
end $$;
grant execute on function public.org_invite_delete(text) to authenticated;

/** Kurum davetini kabul eder (her hesap türü katılabilir). */
create or replace function public.accept_org_invite(invite_code text)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  inv public.org_invites;
  me uuid := auth.uid();
begin
  if me is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.is_banned() then raise exception 'Hesap askıya alındı' using errcode = '42501'; end if;
  select * into inv from public.org_invites where code = upper(btrim(invite_code)) for update;
  if inv.code is null then raise exception 'Davet kodu bulunamadı' using errcode = 'P0002'; end if;
  if inv.accepted_by is not null and inv.accepted_by <> me then raise exception 'Bu davet kullanılmış' using errcode = '22023'; end if;
  if inv.expires_at < now() then raise exception 'Davetin süresi dolmuş' using errcode = '22023'; end if;
  if inv.master then
    update public.org_members set is_master = false where org_id = inv.org_id and is_master and user_id <> me;
    insert into public.org_members (org_id, user_id, role_id, is_master) values (inv.org_id, me, null, true)
    on conflict (org_id, user_id) do update set is_master = true, role_id = null;
  else
    insert into public.org_members (org_id, user_id, role_id) values (inv.org_id, me, inv.role_id)
    on conflict (org_id, user_id) do update set role_id = case when public.org_members.is_master then null else excluded.role_id end;
  end if;
  update public.org_invites set accepted_by = me, accepted_at = now() where code = inv.code;
  return inv.org_id;
end $$;
grant execute on function public.accept_org_invite(text) to authenticated;

/** Yöneticinin rolünü değiştirir (master'ın rolü olmaz; master değiştirilemez). */
create or replace function public.org_member_set(oid uuid, member uuid, rid uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not (public.org_can(oid, 'org.members') or public.is_admin()) then raise exception 'Yönetici düzenleme yetkin yok' using errcode = '42501'; end if;
  if rid is not null and not exists (select 1 from public.org_roles where id = rid and org_id = oid) then
    raise exception 'Rol bu kuruma ait değil' using errcode = '22023';
  end if;
  if exists (select 1 from public.org_members where org_id = oid and user_id = member and is_master) then
    raise exception 'Master yöneticinin rolü değiştirilemez' using errcode = '22023';
  end if;
  update public.org_members set role_id = rid where org_id = oid and user_id = member;
  if not found then raise exception 'Bu kişi kurumda değil' using errcode = 'P0002'; end if;
end $$;
grant execute on function public.org_member_set(uuid, uuid, uuid) to authenticated;

/** Kurumdan çıkarır ya da kişi kendisi ayrılır. Master çıkarılamaz, önce devretmeli. */
create or replace function public.org_member_remove(oid uuid, member uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not (member = auth.uid() or public.org_can(oid, 'org.members') or public.is_admin()) then
    raise exception 'Yönetici çıkarma yetkin yok' using errcode = '42501';
  end if;
  if exists (select 1 from public.org_members where org_id = oid and user_id = member and is_master) then
    raise exception 'Master yönetici çıkarılamaz; önce master yetkisini devret' using errcode = '22023';
  end if;
  delete from public.org_members where org_id = oid and user_id = member;
end $$;
grant execute on function public.org_member_remove(uuid, uuid) to authenticated;

/** Master yetkisini kurumdaki başka bir yöneticiye devreder (master ya da anahtar yöneticisi). */
create or replace function public.org_transfer_master(oid uuid, member uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not (public.is_org_master(oid) or public.is_admin()) then raise exception 'Yalnızca master yönetici devredebilir' using errcode = '42501'; end if;
  if not exists (select 1 from public.org_members where org_id = oid and user_id = member) then
    raise exception 'Bu kişi kurumda değil' using errcode = 'P0002';
  end if;
  update public.org_members set is_master = false where org_id = oid and is_master;
  update public.org_members set is_master = true, role_id = null where org_id = oid and user_id = member;
  if public.is_admin() then perform public.audit('org.master', oid::text, jsonb_build_object('user', member)); end if;
end $$;
grant execute on function public.org_transfer_master(uuid, uuid) to authenticated;

-- ---- Yönetici (anahtar ekibi): kurum açma ve yönetme ---------------
create or replace function public.admin_orgs()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(to_jsonb(o) || jsonb_build_object(
      'members', (select count(*) from public.org_members m where m.org_id = o.id),
      'unit_count', (select count(*) from public.properties p where p.org_id = o.id),
      'master', (select jsonb_build_object('id', m.user_id, 'name', p.name, 'email', u.email)
                 from public.org_members m join public.profiles p on p.id = m.user_id left join auth.users u on u.id = m.user_id
                 where m.org_id = o.id and m.is_master),
      'master_invite', (select i.code from public.org_invites i where i.org_id = o.id and i.master and i.accepted_by is null
                        and i.expires_at > now() order by i.created_at desc limit 1))
    order by o.created_at desc) from public.organizations o), '[]'::jsonb);
end $$;
grant execute on function public.admin_orgs() to authenticated;

/** Kurum açar ya da günceller. p: {id?, name, sector, modules?, status?, units?, contract_until?, billing?, note?, lead_id?}.
    Yeni kurumda modüller verilmezse sektörün varsayılanları, roller sektörün hazır rolleri olur; bağlı başvuru kapanır. */
create or replace function public.admin_org_save(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  oid uuid := nullif(p ->> 'id', '')::uuid;
  sec text := coalesce(p ->> 'sector', '');
  mods text[];
  lead uuid := nullif(p ->> 'lead_id', '')::uuid;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if sec not in ('site','avm','gyo','depo','emlak','family','diger') then raise exception 'Sektör seç' using errcode = '22023'; end if;
  if length(btrim(coalesce(p ->> 'name', ''))) < 2 then raise exception 'Kurum adını yaz' using errcode = '22023'; end if;
  mods := case when p ? 'modules' then array(select distinct x from jsonb_array_elements_text(p -> 'modules') x order by 1)
               else public.sector_modules(sec) end;
  if exists (select 1 from unnest(mods) x where x <> all(public.org_module_list())) then
    raise exception 'Geçersiz modül' using errcode = '22023';
  end if;
  if oid is null then
    insert into public.organizations (name, sector, modules, status, units, contract_until, billing, note, lead_id)
    values (btrim(p ->> 'name'), sec, mods, coalesce(nullif(p ->> 'status', ''), 'active'), nullif(p ->> 'units', '')::int,
            nullif(p ->> 'contract_until', '')::date, coalesce(p -> 'billing', '{}'::jsonb), coalesce(p ->> 'note', ''), lead)
    returning id into oid;
    perform public.org_seed_roles(oid, sec);
    if lead is not null then update public.support_requests set status = 'done' where id = lead; end if;
    perform public.audit('org.create', oid::text, jsonb_build_object('name', p ->> 'name', 'sector', sec));
  else
    update public.organizations set name = btrim(p ->> 'name'), sector = sec, modules = mods,
      status = coalesce(nullif(p ->> 'status', ''), status), units = nullif(p ->> 'units', '')::int,
      contract_until = nullif(p ->> 'contract_until', '')::date, billing = coalesce(p -> 'billing', billing),
      note = coalesce(p ->> 'note', note), updated_at = now()
    where id = oid;
    if not found then raise exception 'Kurum bulunamadı' using errcode = 'P0002'; end if;
    perform public.audit('org.update', oid::text, jsonb_build_object('name', p ->> 'name', 'sector', sec, 'status', p ->> 'status'));
  end if;
  return oid;
end $$;
grant execute on function public.admin_org_save(jsonb) to authenticated;

/** Master yöneticiyi belirler: e-postayla kayıtlı hesap varsa doğrudan atanır, yoksa master davet kodu üretilir. */
create or replace function public.admin_org_set_master(oid uuid, mail text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  uid uuid;
  c text;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if not exists (select 1 from public.organizations where id = oid) then raise exception 'Kurum bulunamadı' using errcode = 'P0002'; end if;
  mail := lower(btrim(coalesce(mail, '')));
  if mail !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Geçerli bir e-posta adresi yaz.' using errcode = '22023'; end if;
  select id into uid from auth.users where lower(email) = mail;
  if uid is not null and exists (select 1 from public.profiles where id = uid) then
    update public.org_members set is_master = false where org_id = oid and is_master and user_id <> uid;
    insert into public.org_members (org_id, user_id, role_id, is_master) values (oid, uid, null, true)
    on conflict (org_id, user_id) do update set is_master = true, role_id = null;
    perform public.audit('org.master', oid::text, jsonb_build_object('user', uid, 'email', mail));
    return jsonb_build_object('status', 'set', 'user', uid);
  end if;
  delete from public.org_invites where org_id = oid and master and accepted_by is null;
  insert into public.org_invites (org_id, master, email) values (oid, true, mail) returning code into c;
  perform public.audit('org.master_invite', oid::text, jsonb_build_object('email', mail));
  return jsonb_build_object('status', 'invited', 'code', c);
end $$;
grant execute on function public.admin_org_set_master(uuid, text) to authenticated;

do $$
begin
  execute 'drop policy if exists not_banned on public.org_members';
  execute 'create policy not_banned on public.org_members as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned())';
end $$;

-- ---------------------------------------------------------------------
-- 17. Site yönetimi (kurumsal yol planı Faz 2)
-- ---------------------------------------------------------------------
-- Sektörü "site" olan kurum: bloklar ve daireler (site_units), her dairenin malik ve kiracıları (site_residents),
-- aylık tahakkuklar (site_charges: aidat, yakıt, demirbaş, özel toplama), ortak giderler, duyurular ve yönetime talepler.
-- Yönetim tarafı kurumun rol yetkileriyle (org_can), sakin tarafı dairedeki kaydıyla erişir. Sakin dekontu yönetim onaylar.
-- Aidatı varsayılan olarak kiracı öder (daire bazında değişir); malik dairesinin tahakkuklarını her zaman görür.

create table if not exists public.site_units (
  id         uuid primary key default gen_random_uuid(),
  org_id     uuid not null references public.organizations(id) on delete cascade,
  block      text not null default '' check (length(block) <= 40),
  no         text not null check (length(btrim(no)) between 1 and 20),
  area       numeric check (area is null or area > 0),
  share      numeric check (share is null or share > 0),
  aidat      numeric check (aidat is null or aidat >= 0),
  payer      text not null default 'kiraci' check (payer in ('kiraci','malik')),
  note       text not null default '' check (length(note) <= 500),
  created_at timestamptz not null default now(),
  unique (org_id, block, no)
);

create table if not exists public.site_residents (
  id         uuid primary key default gen_random_uuid(),
  org_id     uuid not null references public.organizations(id) on delete cascade,
  unit_id    uuid not null references public.site_units(id) on delete cascade,
  user_id    uuid references public.profiles(id) on delete set null,
  role       text not null check (role in ('malik','kiraci')),
  name       text not null default '' check (length(name) <= 120),
  phone      text not null default '' check (length(phone) <= 30),
  email      text not null default '' check (length(email) <= 200),
  lives_here boolean not null default true,
  code       text not null unique default ('S' || upper(substr(md5(gen_random_uuid()::text), 1, 7))),
  created_at timestamptz not null default now()
);
create index if not exists site_residents_user on public.site_residents (user_id);
create index if not exists site_residents_unit on public.site_residents (unit_id);

create table if not exists public.site_charges (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null references public.organizations(id) on delete cascade,
  unit_id       uuid not null references public.site_units(id) on delete cascade,
  month         text not null check (month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  kind          text not null default 'aidat' check (kind in ('aidat','yakit','demirbas','ozel')),
  title         text not null default '' check (length(title) <= 120),
  amount        numeric not null check (amount >= 0),
  status        text not null default 'open' check (status in ('open','review','partial','paid','rejected')),
  paid_amount   numeric not null default 0 check (paid_amount >= 0),
  paid_on       date,
  receipt_name  text not null default '',
  receipt_path  text,
  note          text,
  reject_reason text,
  method        text not null default 'dekont' check (method in ('dekont','havale','nakit','pos')),
  paid_by       uuid references public.profiles(id) on delete set null,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  unique (unit_id, month, kind, title)
);
create index if not exists site_charges_org on public.site_charges (org_id, month);

create table if not exists public.site_expenses (
  id         uuid primary key default gen_random_uuid(),
  org_id     uuid not null references public.organizations(id) on delete cascade,
  cat        text not null check (length(cat) between 1 and 60),
  amount     numeric not null check (amount >= 0),
  spent_on   date not null default current_date,
  note       text not null default '' check (length(note) <= 500),
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);

create table if not exists public.site_announcements (
  id         uuid primary key default gen_random_uuid(),
  org_id     uuid not null references public.organizations(id) on delete cascade,
  title      text not null check (length(btrim(title)) between 2 and 120),
  body       text not null default '' check (length(body) <= 4000),
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);

create table if not exists public.site_requests (
  id         uuid primary key default gen_random_uuid(),
  org_id     uuid not null references public.organizations(id) on delete cascade,
  unit_id    uuid references public.site_units(id) on delete set null,
  user_id    uuid references public.profiles(id) on delete set null default auth.uid(),
  cat        text not null default 'genel' check (cat in ('ariza','aidat','genel')),
  title      text not null check (length(btrim(title)) between 2 and 120),
  body       text not null default '' check (length(body) <= 4000),
  status     int not null default 0 check (status between 0 and 3),
  reply      text not null default '' check (length(reply) <= 4000),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

/** Oturumdaki kişi bu dairenin maliki ya da kiracısı mı? (rolü döner) */
create or replace function public.site_role(unit uuid)
returns text language sql stable security definer set search_path = public as $$
  select case when bool_or(role = 'malik') then 'malik' when bool_or(role = 'kiraci') then 'kiraci' end
  from public.site_residents where unit_id = unit and user_id = auth.uid()
$$;
/** Oturumdaki kişi bu sitede oturan ya da daire sahibi mi? */
create or replace function public.is_site_resident(oid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.site_residents where org_id = oid and user_id = auth.uid())
$$;
grant execute on function public.site_role(uuid), public.is_site_resident(uuid) to authenticated;

do $$
declare t text;
begin
  foreach t in array array['site_units','site_residents','site_charges','site_expenses','site_announcements','site_requests'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists not_banned on public.%I', t);
    execute format('create policy not_banned on public.%I as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned())', t);
  end loop;
end $$;

drop policy if exists su_read on public.site_units;
create policy su_read on public.site_units for select to authenticated
  using (public.is_org_member(org_id) or public.site_role(id) is not null or public.is_admin());
drop policy if exists su_write on public.site_units;
create policy su_write on public.site_units for all to authenticated
  using (public.org_can(org_id, 'units.manage')) with check (public.org_can(org_id, 'units.manage'));

drop policy if exists sr_read on public.site_residents;
create policy sr_read on public.site_residents for select to authenticated
  using (public.is_org_member(org_id) or user_id = auth.uid() or public.is_admin());
drop policy if exists sr_write on public.site_residents;
create policy sr_write on public.site_residents for all to authenticated
  using (public.org_can(org_id, 'residents.manage'))
  with check (public.org_can(org_id, 'residents.manage') and exists (select 1 from public.site_units u where u.id = unit_id and u.org_id = site_residents.org_id));

drop policy if exists sc_read on public.site_charges;
create policy sc_read on public.site_charges for select to authenticated
  using (public.is_org_member(org_id) or public.site_role(unit_id) is not null or public.is_admin());
drop policy if exists sc_insert on public.site_charges;
create policy sc_insert on public.site_charges for insert to authenticated
  with check (public.org_can(org_id, 'charges.manage') and exists (select 1 from public.site_units u where u.id = unit_id and u.org_id = site_charges.org_id));
drop policy if exists sc_update on public.site_charges;
create policy sc_update on public.site_charges for update to authenticated
  using (public.org_can(org_id, 'charges.manage') or public.org_can(org_id, 'payments.approve') or public.site_role(unit_id) is not null)
  with check (public.org_can(org_id, 'charges.manage') or public.org_can(org_id, 'payments.approve') or public.site_role(unit_id) is not null);
drop policy if exists sc_delete on public.site_charges;
create policy sc_delete on public.site_charges for delete to authenticated
  using (public.org_can(org_id, 'charges.manage') and status = 'open');

/** Tahakkuk koruması: sakin yalnızca ödeme bilgisini girip onaya gönderir; onay ve tutar yönetimin yetkisindedir. */
create or replace function public.guard_site_charges()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  approve boolean := public.org_can(new.org_id, 'payments.approve');
  manage boolean := public.org_can(new.org_id, 'charges.manage');
begin
  new.updated_at := now();
  if auth.uid() is null or public.is_admin() then return new; end if;
  if new.org_id <> old.org_id or new.unit_id <> old.unit_id then raise exception 'Tahakkuk taşınamaz' using errcode = '42501'; end if;
  if not manage and (new.amount <> old.amount or new.kind <> old.kind or new.title <> old.title or new.month <> old.month) then
    raise exception 'Tahakkuku yalnızca yönetim değiştirebilir' using errcode = '42501';
  end if;
  if approve then return new; end if;
  if manage and new.status = old.status and new.paid_amount = old.paid_amount then return new; end if;
  -- Sakin: ödenmiş tahakkuku değiştiremez, yalnızca dekontla onaya gönderir.
  if old.status = 'paid' then raise exception 'Ödenmiş tahakkuk değiştirilemez' using errcode = '42501'; end if;
  if new.status <> 'review' then raise exception 'Ödemeyi yalnızca yönetim onaylayabilir' using errcode = '42501'; end if;
  if new.paid_amount <= 0 then raise exception 'Ödenen tutarı yaz' using errcode = '22023'; end if;
  new.paid_by := auth.uid();
  new.reject_reason := null;
  new.method := 'dekont';
  return new;
end $$;
drop trigger if exists guard_site_charges on public.site_charges;
create trigger guard_site_charges before update on public.site_charges for each row execute function public.guard_site_charges();

drop policy if exists se_read on public.site_expenses;
create policy se_read on public.site_expenses for select to authenticated
  using (public.org_can(org_id, 'expenses.manage') or public.org_can(org_id, 'reports.view') or public.is_admin());
drop policy if exists se_write on public.site_expenses;
create policy se_write on public.site_expenses for all to authenticated
  using (public.org_can(org_id, 'expenses.manage')) with check (public.org_can(org_id, 'expenses.manage'));

drop policy if exists sa_read on public.site_announcements;
create policy sa_read on public.site_announcements for select to authenticated
  using (public.is_org_member(org_id) or public.is_site_resident(org_id) or public.is_admin());
drop policy if exists sa_write on public.site_announcements;
create policy sa_write on public.site_announcements for all to authenticated
  using (public.org_can(org_id, 'announce')) with check (public.org_can(org_id, 'announce') and created_by = auth.uid());

drop policy if exists sq_read on public.site_requests;
create policy sq_read on public.site_requests for select to authenticated
  using (public.is_org_member(org_id) or user_id = auth.uid() or public.is_admin());
drop policy if exists sq_insert on public.site_requests;
create policy sq_insert on public.site_requests for insert to authenticated
  with check (user_id = auth.uid() and status = 0 and reply = ''
              and exists (select 1 from public.site_residents r where r.org_id = site_requests.org_id and r.user_id = auth.uid()
                          and (site_requests.unit_id is null or r.unit_id = site_requests.unit_id)));
drop policy if exists sq_update on public.site_requests;
create policy sq_update on public.site_requests for update to authenticated
  using (public.org_can(org_id, 'requests.manage')) with check (public.org_can(org_id, 'requests.manage'));

/** Kurum yönetiminde bu yetkisi olanlar (bildirim alıcıları). */
create or replace function public.org_people(oid uuid, perm text)
returns setof uuid language sql stable security definer set search_path = public as $$
  select m.user_id from public.org_members m left join public.org_roles r on r.id = m.role_id
  where m.org_id = oid and (m.is_master or perm = any(coalesce(r.perms, '{}')))
$$;
revoke execute on function public.org_people(uuid, text) from public, anon, authenticated;

create or replace function public.unit_label(unit uuid)
returns text language sql stable security definer set search_path = public as $$
  select case when block <> '' then block || ' Blok ' else '' end || case when no ~ '^[0-9]' then 'No ' else '' end || no from public.site_units where id = unit
$$;

/** Tahakkuk kaleminin bildirimdeki adı ("Kasım aidatı", "Kasım kirası"…). */
create or replace function public.charge_word(k text, title text)
returns text language sql immutable as $$
  select case k when 'aidat' then 'aidatı' when 'kira' then 'kirası' when 'ortak_gider' then 'ortak gideri' when 'ciro' then 'ciro farkı'
                when 'yakit' then 'yakıt payı' when 'demirbas' then 'demirbaş payı' else coalesce(nullif(title, ''), 'tahakkuku') end
$$;
revoke execute on function public.unit_label(uuid) from public, anon, authenticated;

/** Bildirimler: dekont geldi (yönetime), onay/red (ödeyene), duyuru (sakinlere), talep (yönetime ve talep sahibine). */
create or replace function public.on_site_charge_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare lbl text := public.unit_label(new.unit_id);
begin
  if new.status = 'review' and old.status is distinct from 'review' then
    insert into public.notifications (user_id, title, body, url)
    select u, lbl || ': dekont geldi', new.month || ' ' || public.charge_word(new.kind, new.title)
             || ' için ' || public.fmt_tl(new.paid_amount) || ' ödendi.', '/uygulama/site'
    from public.org_people(new.org_id, 'payments.approve') u where u is distinct from auth.uid();
  elsif new.status in ('paid','partial','rejected') and old.status = 'review' and new.paid_by is not null then
    insert into public.notifications (user_id, title, body, url)
    values (new.paid_by, case when new.status = 'rejected' then 'Dekont reddedildi' else 'Ödemen onaylandı' end,
            lbl || ' · ' || new.month || case when new.status = 'rejected' then ': ' || coalesce(new.reject_reason, '') else '' end, '/uygulama/sitem');
  end if;
  return new;
end $$;
drop trigger if exists on_site_charge_change on public.site_charges;
create trigger on_site_charge_change after update on public.site_charges for each row execute function public.on_site_charge_change();

create or replace function public.on_site_announcement()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.notifications (user_id, title, body, url)
  select distinct r.user_id, 'Duyuru: ' || new.title, left(new.body, 240), '/uygulama/sitem'
  from public.site_residents r where r.org_id = new.org_id and r.user_id is not null;
  return new;
end $$;
drop trigger if exists on_site_announcement on public.site_announcements;
create trigger on_site_announcement after insert on public.site_announcements for each row execute function public.on_site_announcement();

create or replace function public.on_site_request()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.notifications (user_id, title, body, url)
    select u, coalesce(public.unit_label(new.unit_id) || ': ', '') || 'yeni talep', new.title, '/uygulama/site'
    from public.org_people(new.org_id, 'requests.manage') u;
  elsif (new.status <> old.status or new.reply <> old.reply) and new.user_id is not null then
    insert into public.notifications (user_id, title, body, url)
    values (new.user_id, 'Talebin güncellendi', new.title || case when new.reply <> '' then ': ' || left(new.reply, 200) else '' end, '/uygulama/sitem');
  end if;
  return null;
end $$;
drop trigger if exists on_site_request on public.site_requests;
create trigger on_site_request after insert or update on public.site_requests for each row execute function public.on_site_request();

/** Daire davet kodunu kabul eder: kayıt oturumdaki hesaba bağlanır (malik ya da kiracı olarak). */
create or replace function public.accept_site_invite(invite_code text)
returns uuid language plpgsql security definer set search_path = public as $$
declare r public.site_residents;
begin
  if auth.uid() is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.is_banned() then raise exception 'Hesap askıya alındı' using errcode = '42501'; end if;
  select * into r from public.site_residents where code = upper(btrim(invite_code)) for update;
  if r.id is null then raise exception 'Davet kodu bulunamadı' using errcode = 'P0002'; end if;
  if r.user_id is not null and r.user_id <> auth.uid() then raise exception 'Bu davet kullanılmış' using errcode = '22023'; end if;
  update public.site_residents set user_id = auth.uid() where id = r.id;
  return r.unit_id;
end $$;
grant execute on function public.accept_site_invite(text) to authenticated;

/** Sakinin daireleri: site, daire, rolü, aidatı kimin ödediği. */
create or replace function public.my_site_units()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'unit_id', u.id, 'org_id', o.id, 'org', o.name, 'block', u.block, 'no', u.no, 'area', u.area, 'aidat', u.aidat,
    'payer', u.payer, 'role', r.role, 'lives_here', r.lives_here) order by o.name, u.block, u.no), '[]'::jsonb)
  from public.site_residents r join public.site_units u on u.id = r.unit_id join public.organizations o on o.id = u.org_id
  where r.user_id = auth.uid()
$$;
grant execute on function public.my_site_units() to authenticated;

-- Dosyalar: site dekontları "site-<kurum>/<dosya>" klasöründe; yönetim ve o sitenin sakinleri erişir.
create or replace function public.site_folder_ok(folder text)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare oid uuid;
begin
  if folder is null or folder !~ '^site-[0-9a-f-]{36}$' then return false; end if;
  oid := substr(folder, 6)::uuid;
  return public.is_org_member(oid) or public.is_site_resident(oid);
end $$;
grant execute on function public.site_folder_ok(text) to authenticated;
drop policy if exists site_files_read on storage.objects;
create policy site_files_read on storage.objects for select to authenticated
  using (bucket_id = 'evim' and public.site_folder_ok((storage.foldername(name))[1]));
drop policy if exists site_files_write on storage.objects;
create policy site_files_write on storage.objects for insert to authenticated
  with check (bucket_id = 'evim' and public.site_folder_ok((storage.foldername(name))[1]));


-- ---------------------------------------------------------------------
-- 18. Site: mülk–daire bağlantısı, aidat hatırlatmaları, işletme projesi, yönetim kurulu raporu
-- ---------------------------------------------------------------------
-- Ev sahibi anahtar'daki mülkünü sitedeki dairesine bağlar (dairenin maliki olarak kayıtlıysa). Bağlı mülkün
-- kiracısı o dairenin kiracısı sayılır: aidatını görür ve öder, duyuruları alır, yönetime talep açar.

alter table public.properties add column if not exists site_unit_id uuid references public.site_units(id) on delete set null;

/** Kişinin site daireleri: doğrudan kaydı (malik / kiracı) ve bağlı mülkünün kiracısı olarak. */
create or replace function public.site_links(uid uuid)
returns table (unit_id uuid, org_id uuid, role text) language sql stable security definer set search_path = public as $$
  select r.unit_id, r.org_id, r.role from public.site_residents r where r.user_id = uid
  union
  select u.id, u.org_id, 'kiraci' from public.properties p
    join public.site_units u on u.id = p.site_unit_id
    join public.memberships m on m.property_id = p.id and m.role = 'tenant'
   where m.user_id = uid
$$;
revoke execute on function public.site_links(uuid) from public, anon, authenticated;

create or replace function public.site_role(unit uuid)
returns text language sql stable security definer set search_path = public as $$
  select case when bool_or(role = 'malik') then 'malik' when bool_or(role = 'kiraci') then 'kiraci' end
  from public.site_links(auth.uid()) where unit_id = unit
$$;
create or replace function public.is_site_resident(oid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.site_links(auth.uid()) where org_id = oid)
$$;

create or replace function public.my_site_units()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'unit_id', u.id, 'org_id', o.id, 'org', o.name, 'block', u.block, 'no', u.no, 'area', u.area, 'aidat', u.aidat,
    'payer', u.payer, 'role', l.role,
    'property_id', (select p.id from public.properties p where p.site_unit_id = u.id
                     and (p.owner_id = auth.uid() or exists (select 1 from public.memberships m where m.property_id = p.id and m.user_id = auth.uid()))
                     limit 1)) order by o.name, u.block, u.no), '[]'::jsonb)
  from (select unit_id, case when bool_or(role = 'malik') then 'malik' else 'kiraci' end as role
          from public.site_links(auth.uid()) group by unit_id) l
  join public.site_units u on u.id = l.unit_id join public.organizations o on o.id = u.org_id
$$;

drop policy if exists sq_insert on public.site_requests;
create policy sq_insert on public.site_requests for insert to authenticated
  with check (user_id = auth.uid() and status = 0 and reply = '' and public.is_site_resident(org_id)
              and (unit_id is null or public.site_role(unit_id) is not null));

/** Mülkü site dairesine bağlar ya da bağı kaldırır (unit boş). Yalnızca mülkün sahibi, dairenin maliki olarak. */
create or replace function public.link_site_unit(pid text, unit uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner(pid) then raise exception 'Yalnızca mülk sahibi bağlayabilir' using errcode = '42501'; end if;
  if unit is not null and not exists (select 1 from public.site_residents where unit_id = unit and user_id = auth.uid() and role = 'malik') then
    raise exception 'Bu dairenin maliki olarak kayıtlı değilsin' using errcode = '42501';
  end if;
  if unit is not null and exists (select 1 from public.properties where site_unit_id = unit and id <> pid) then
    raise exception 'Bu daire başka bir mülke bağlı' using errcode = '23505';
  end if;
  update public.properties set site_unit_id = unit where id = pid;
end $$;
grant execute on function public.link_site_unit(text, uuid) to authenticated;

/** Bağlantı başka yoldan (doğrudan güncelleme) kurulamaz. */
create or replace function public.guard_site_link()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.site_unit_id is distinct from old.site_unit_id and new.site_unit_id is not null and auth.uid() is not null
     and not public.is_admin()
     and not exists (select 1 from public.site_residents where unit_id = new.site_unit_id and user_id = auth.uid() and role = 'malik') then
    raise exception 'Bu dairenin maliki olarak kayıtlı değilsin' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists guard_site_link on public.properties;
create trigger guard_site_link before update on public.properties for each row execute function public.guard_site_link();

/** Yönetim için: dairelere ev sahibi aracılığıyla bağlanan kiracılar (ad ve mülk adı; iletişim bilgisi verilmez). */
create or replace function public.site_linked_tenants(oid uuid)
returns table (unit_id uuid, name text) language sql stable security definer set search_path = public as $$
  select p.site_unit_id, coalesce(nullif(m.display_name, ''), pr.name)
  from public.properties p join public.site_units u on u.id = p.site_unit_id
  join public.memberships m on m.property_id = p.id and m.role = 'tenant' join public.profiles pr on pr.id = m.user_id
  where u.org_id = oid and public.is_org_member(oid)
$$;
grant execute on function public.site_linked_tenants(uuid) to authenticated;

-- ---- İşletme projesi (yıllık bütçe) -----------------------------------
-- items: [{cat, amount}] yıllık tutarlar. KMK md. 37: işletme projesi kat malikleri kurulunca onaylanır; giderler
-- (yönetim planında aksi yoksa) arsa payına göre paylaştırılır. Malik ve kiracılar da okur.
create table if not exists public.site_budgets (
  org_id      uuid not null references public.organizations(id) on delete cascade,
  year        int not null check (year between 2000 and 2100),
  items       jsonb not null default '[]'::jsonb check (jsonb_typeof(items) = 'array'),
  method      text not null default 'share' check (method in ('share','area','equal')),
  note        text not null default '' check (length(note) <= 2000),
  approved_on date,
  updated_at  timestamptz not null default now(),
  primary key (org_id, year)
);
alter table public.site_budgets enable row level security;
drop policy if exists sb_read on public.site_budgets;
create policy sb_read on public.site_budgets for select to authenticated
  using (public.is_org_member(org_id) or public.is_site_resident(org_id) or public.is_admin());
drop policy if exists sb_write on public.site_budgets;
create policy sb_write on public.site_budgets for all to authenticated
  using (public.org_can(org_id, 'charges.manage')) with check (public.org_can(org_id, 'charges.manage'));
drop policy if exists not_banned on public.site_budgets;
create policy not_banned on public.site_budgets as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());

-- ---- Aidat hatırlatmaları ------------------------------------------------
-- Ödeyene (dairenin "aidatı kim öder" seçimine göre; kiracı yoksa malike): ay sonundan 3 gün önce, ay sonunda,
-- ay sonundan 5 ve 15 gün sonra. Kullanıcı ayarlardan kapatabilir (remindAidat). Kanallar push/e-posta/SMS (push fonksiyonu).
create or replace function public.site_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  with due as (
    select c.*, coalesce(c.due_on, (date_trunc('month', to_date(c.month, 'YYYY-MM')) + interval '1 month' - interval '1 day')::date) as last_day,
           u.payer, public.unit_label(c.unit_id) as lbl
    from public.site_charges c join public.site_units u on u.id = c.unit_id
    join public.organizations o on o.id = c.org_id and o.status = 'active'
    where c.status in ('open','partial','rejected')
  ), stage as (
    select d.*, case today - d.last_day when -3 then 'soon' when 0 then 'due' when 5 then 'late' when 15 then 'late2' end as st
    from due d
  ), cand as (
    -- Dairenin hesabı bağlı kişileri: doğrudan kayıtlı malik/kiracı ve bağlı mülkün kiracısı.
    select s.*, x.user_id, x.role from stage s
    join lateral (
      select r.user_id, r.role from public.site_residents r where r.unit_id = s.unit_id and r.user_id is not null
      union
      select m.user_id, 'kiraci' from public.properties p join public.memberships m on m.property_id = p.id and m.role = 'tenant'
       where p.site_unit_id = s.unit_id
    ) x on true
    where s.st is not null
  ), who as (
    -- Ödeyen: dairede seçilen rol (aidatı kim öder); o rolde kimse yoksa diğer rol.
    select c.* from cand c
    where c.role = c.payer or not exists (select 1 from cand c2 where c2.id = c.id and c2.role = c.payer)
  )
  insert into public.notifications (user_id, title, body, url, tag)
  select distinct on (w.user_id, w.id) w.user_id,
         w.lbl || case when w.kind = 'kira' then ': kira ' else ': aidat ' end || case when w.st in ('late','late2') then 'gecikti' else 'günü yaklaşıyor' end,
         to_char(to_date(w.month, 'YYYY-MM'), 'MM.YYYY') || ' ' || public.charge_word(w.kind, w.title)
           || ' ' || public.fmt_tl(w.amount - case when w.status = 'partial' then w.paid_amount else 0 end)
           || case when w.st in ('late','late2') then ', son gün ' || to_char(w.last_day, 'DD.MM.YYYY') || ' idi.' else ', son gün ' || to_char(w.last_day, 'DD.MM.YYYY') || '.' end,
         '/uygulama/sitem', 'aidat-' || w.st || '-' || w.id
  from who w left join public.profiles pr on pr.id = w.user_id
  where coalesce((pr.settings ->> 'remindAidat')::boolean, true)
  on conflict do nothing;
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_reminders(date) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-site-reminders';
    perform cron.schedule('anahtar-site-reminders', '5 6 * * *', 'select public.site_reminders()');
  end if;
end $$;

-- ---- Yönetim kurulu raporu ----------------------------------------------
/** Dönem raporu (period: month | year; ref: dönemden bir gün): tahakkuk ve tahsilat (türe göre), giderler (kaleme göre),
    bütçe karşılaştırması, borçlular, talepler. Yönetimde "Raporlar" yetkisi olan ve report edge fonksiyonu (service_role) çağırır. */
create or replace function public.site_report(oid uuid, period text, ref date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  d0 date := case when period = 'year' then date_trunc('year', ref)::date else date_trunc('month', ref)::date end;
  d1 date := case when period = 'year' then (date_trunc('year', ref) + interval '1 year')::date else (date_trunc('month', ref) + interval '1 month')::date end;
  m0 text := to_char(d0, 'YYYY-MM');
  m1 text := to_char(d1 - 1, 'YYYY-MM');
  yr int := extract(year from d0)::int;
begin
  if auth.uid() is not null and not public.org_can(oid, 'reports.view') and not public.is_admin() then
    raise exception 'Rapor yetkin yok' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'org', (select name from public.organizations where id = oid),
    'sector', (select sector from public.organizations where id = oid),
    'period', period, 'from', d0, 'to', d1 - 1,
    'units', (select count(*) from public.site_units where org_id = oid),
    'charges', (select coalesce(jsonb_agg(x order by x.kind), '[]'::jsonb) from (
        select kind, sum(amount) as charged,
               sum(case when status = 'paid' then amount when status in ('partial') then paid_amount else 0 end) as collected
        from public.site_charges where org_id = oid and month between m0 and m1 group by kind) x),
    'expenses', (select coalesce(jsonb_agg(x order by x.total desc), '[]'::jsonb) from (
        select cat, sum(amount) as total from public.site_expenses where org_id = oid and spent_on >= d0 and spent_on < d1 group by cat) x),
    'budget', (select case when b.org_id is null then null else jsonb_build_object('year', b.year, 'approved_on', b.approved_on,
                 'items', b.items, 'total', (select coalesce(sum((i ->> 'amount')::numeric), 0) from jsonb_array_elements(b.items) i)) end
               from (select 1) one left join public.site_budgets b on b.org_id = oid and b.year = yr),
    'debtors', (select coalesce(jsonb_agg(x order by x.unpaid desc), '[]'::jsonb) from (
        select public.unit_label(unit_id) as unit, sum(amount - case when status = 'partial' then paid_amount else 0 end) as unpaid
        from public.site_charges where org_id = oid and status <> 'paid' and month <= m1
          and (date_trunc('month', to_date(month, 'YYYY-MM')) + interval '1 month')::date <= least(d1, current_date)
        group by unit_id order by 2 desc limit 20) x),
    'requests', jsonb_build_object(
        'opened', (select count(*) from public.site_requests where org_id = oid and created_at >= d0 and created_at < d1),
        'open', (select count(*) from public.site_requests where org_id = oid and status < 3)));
end $$;
grant execute on function public.site_report(uuid, text, date) to authenticated;

/** Rapor alıcıları: etkin site kurumlarında "Raporlar" yetkisi olan yöneticiler (master dahil). */
create or replace function public.site_report_recipients()
returns table (org_id uuid, user_id uuid, email text, name text, lang text) language sql stable security definer set search_path = public as $$
  select o.id, p.id, u.email::text, p.name, p.lang
  from public.organizations o
  cross join lateral public.org_people(o.id, 'reports.view') pp(uid)
  join public.profiles p on p.id = pp.uid join auth.users u on u.id = p.id
  where o.sector in ('site','avm','depo','gyo') and o.status = 'active' and coalesce((p.settings ->> 'siteReport')::boolean, true)
$$;
revoke execute on function public.site_report_recipients() from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 19. Ticari portföy: AVM, depo ve GYO (kurumsal yol planı Faz 3)
-- ---------------------------------------------------------------------
-- Site altyapısı (birim, sakin, tahakkuk, gider, duyuru, talep) ticari kurumlarda da kullanılır; birime kira sözleşmesi
-- bilgisi eklenir. Tahakkuk türleri: kira, ortak alan gideri (ortak_gider), ciro farkı (ciro). Döviz kirası tahakkuk anında
-- girilen kurla TL'ye çevrilir (asıl tutar ve kur saklanır). Ciroya bağlı kira: kiracı aylık cirosunu bildirir, yönetim onaylayınca
-- "cironun %X'i sabit kirayı aşarsa aradaki fark" tahakkuk edilir. Endeksleme: sözleşme yıldönümünde TÜFE (12 aylık ortalama) ya da
-- sözleşmedeki sabit oranla artış; her değişiklik site_rent_changes'e yazılır.

alter table public.site_units add column if not exists rent          numeric check (rent is null or rent >= 0);
alter table public.site_units add column if not exists currency      text not null default 'TRY';
alter table public.site_units add column if not exists turnover_rate numeric check (turnover_rate is null or (turnover_rate >= 0 and turnover_rate <= 100));
alter table public.site_units add column if not exists lease_start   date;
alter table public.site_units add column if not exists lease_end     date;
alter table public.site_units add column if not exists index_kind    text not null default 'tufe';
alter table public.site_units add column if not exists index_rate    numeric check (index_rate is null or (index_rate >= 0 and index_rate <= 100));
alter table public.site_units add column if not exists vat           boolean not null default false;
alter table public.site_units add column if not exists stopaj        boolean not null default false;
alter table public.site_units add column if not exists due_day       int check (due_day is null or due_day between 1 and 28);
alter table public.site_units drop constraint if exists site_units_currency_check;
alter table public.site_units add constraint site_units_currency_check check (currency in ('TRY','USD','EUR'));
alter table public.site_units drop constraint if exists site_units_index_kind_check;
alter table public.site_units add constraint site_units_index_kind_check check (index_kind in ('tufe','sabit','yok'));
alter table public.site_units drop constraint if exists site_units_tax_check;
alter table public.site_units add constraint site_units_tax_check check (not (vat and stopaj));

alter table public.site_charges drop constraint if exists site_charges_kind_check;
alter table public.site_charges add constraint site_charges_kind_check check (kind in ('aidat','yakit','demirbas','ozel','kira','ortak_gider','ciro'));
alter table public.site_charges add column if not exists currency    text not null default 'TRY';
alter table public.site_charges add column if not exists fx          numeric check (fx is null or fx > 0);
alter table public.site_charges add column if not exists orig_amount numeric check (orig_amount is null or orig_amount >= 0);
alter table public.site_charges add column if not exists due_on      date;
alter table public.site_charges drop constraint if exists site_charges_currency_check;
alter table public.site_charges add constraint site_charges_currency_check check (currency in ('TRY','USD','EUR'));

/** Sakin tahakkukun tutar, kur ve vadesini de değiştiremez (18. bölümdeki korumaya ek alanlar). */
create or replace function public.guard_site_charges()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  approve boolean := public.org_can(new.org_id, 'payments.approve');
  manage boolean := public.org_can(new.org_id, 'charges.manage');
begin
  new.updated_at := now();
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

/** Birim etiketi: sitede "A Blok No 3", ticari kurumlarda "Zemin kat · Z-12". */
create or replace function public.unit_label(unit uuid)
returns text language sql stable security definer set search_path = public as $$
  select case when o.sector = 'site' then case when u.block <> '' then u.block || ' Blok ' else '' end || case when u.no ~ '^[0-9]' then 'No ' else '' end || u.no
              else case when u.block <> '' then u.block || ' · ' else '' end || u.no end
  from public.site_units u join public.organizations o on o.id = u.org_id where u.id = unit
$$;
revoke execute on function public.unit_label(uuid) from public, anon, authenticated;

create table if not exists public.site_rent_changes (
  id         uuid primary key default gen_random_uuid(),
  org_id     uuid not null references public.organizations(id) on delete cascade,
  unit_id    uuid not null references public.site_units(id) on delete cascade,
  from_date  date not null,
  old_amount numeric,
  new_amount numeric not null check (new_amount >= 0),
  currency   text not null default 'TRY' check (currency in ('TRY','USD','EUR')),
  reason     text not null default '' check (length(reason) <= 200),
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);

create table if not exists public.site_turnovers (
  id            uuid primary key default gen_random_uuid(),
  org_id        uuid not null references public.organizations(id) on delete cascade,
  unit_id       uuid not null references public.site_units(id) on delete cascade,
  month         text not null check (month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  amount        numeric not null check (amount >= 0),
  note          text not null default '' check (length(note) <= 500),
  status        text not null default 'reported' check (status in ('reported','approved','rejected')),
  reject_reason text,
  reported_by   uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  unique (unit_id, month)
);

do $$
declare t text;
begin
  foreach t in array array['site_rent_changes','site_turnovers'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists not_banned on public.%I', t);
    execute format('create policy not_banned on public.%I as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned())', t);
  end loop;
end $$;

drop policy if exists src_read on public.site_rent_changes;
create policy src_read on public.site_rent_changes for select to authenticated
  using (public.is_org_member(org_id) or public.site_role(unit_id) is not null or public.is_admin());
drop policy if exists src_write on public.site_rent_changes;
create policy src_write on public.site_rent_changes for all to authenticated
  using (public.org_can(org_id, 'charges.manage')) with check (public.org_can(org_id, 'charges.manage'));

drop policy if exists st_read on public.site_turnovers;
create policy st_read on public.site_turnovers for select to authenticated
  using (public.is_org_member(org_id) or public.site_role(unit_id) is not null or public.is_admin());
drop policy if exists st_insert on public.site_turnovers;
create policy st_insert on public.site_turnovers for insert to authenticated
  with check (exists (select 1 from public.site_units u where u.id = unit_id and u.org_id = site_turnovers.org_id)
              and (public.org_can(org_id, 'charges.manage')
                   or (public.site_role(unit_id) = 'kiraci' and status = 'reported' and reported_by = auth.uid())));
drop policy if exists st_update on public.site_turnovers;
create policy st_update on public.site_turnovers for update to authenticated
  using (public.org_can(org_id, 'charges.manage') or public.site_role(unit_id) = 'kiraci')
  with check (public.org_can(org_id, 'charges.manage') or public.site_role(unit_id) = 'kiraci');

/** Ciro koruması: kiracı onaylanmış ciroyu değiştiremez; düzeltme yeniden onaya düşer. Onay/red yönetimde. */
create or replace function public.guard_site_turnovers()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.updated_at := now();
  if auth.uid() is null or public.is_admin() or public.org_can(new.org_id, 'charges.manage') then return new; end if;
  if new.unit_id <> old.unit_id or new.month <> old.month or new.org_id <> old.org_id then raise exception 'Ciro kaydı taşınamaz' using errcode = '42501'; end if;
  if old.status = 'approved' then raise exception 'Onaylanmış ciro değiştirilemez' using errcode = '42501'; end if;
  new.status := 'reported';
  new.reject_reason := null;
  new.reported_by := auth.uid();
  return new;
end $$;
drop trigger if exists guard_site_turnovers on public.site_turnovers;
create trigger guard_site_turnovers before update on public.site_turnovers for each row execute function public.guard_site_turnovers();

create or replace function public.on_site_turnover()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'reported' and (tg_op = 'INSERT' or old.status is distinct from 'reported' or old.amount <> new.amount) then
    insert into public.notifications (user_id, title, body, url)
    select u, public.unit_label(new.unit_id) || ': ciro bildirildi', new.month || ' cirosu ' || public.fmt_tl(new.amount) || '.', '/uygulama/site'
    from public.org_people(new.org_id, 'charges.manage') u where u is distinct from auth.uid();
  elsif tg_op = 'UPDATE' and new.status <> old.status and new.reported_by is not null then
    insert into public.notifications (user_id, title, body, url)
    values (new.reported_by, case when new.status = 'approved' then 'Ciro bildirimin onaylandı' else 'Ciro bildirimin reddedildi' end,
            public.unit_label(new.unit_id) || ' · ' || new.month || coalesce(': ' || new.reject_reason, ''), '/uygulama/sitem');
  end if;
  return null;
end $$;
drop trigger if exists on_site_turnover on public.site_turnovers;
create trigger on_site_turnover after insert or update on public.site_turnovers for each row execute function public.on_site_turnover();

/** Sakinin/kiracının birimleri: sektör ve sözleşme özeti de döner (ekran sözcükleri ve ciro bildirimi için). */
create or replace function public.my_site_units()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'unit_id', u.id, 'org_id', o.id, 'org', o.name, 'sector', o.sector, 'block', u.block, 'no', u.no, 'area', u.area, 'aidat', u.aidat,
    'payer', u.payer, 'role', l.role, 'rent', u.rent, 'currency', u.currency, 'turnover_rate', u.turnover_rate,
    'lease_start', u.lease_start, 'lease_end', u.lease_end,
    'property_id', (select p.id from public.properties p where p.site_unit_id = u.id
                     and (p.owner_id = auth.uid() or exists (select 1 from public.memberships m where m.property_id = p.id and m.user_id = auth.uid()))
                     limit 1)) order by o.name, u.block, u.no), '[]'::jsonb)
  from (select unit_id, case when bool_or(role = 'malik') then 'malik' else 'kiraci' end as role
          from public.site_links(auth.uid()) group by unit_id) l
  join public.site_units u on u.id = l.unit_id join public.organizations o on o.id = u.org_id
$$;

-- =====================================================================
-- 20. Kurum master yöneticisi mülk sahibidir; sözleşmedeki adede kadar mülk; anahtar ekibi müşteri adına mülk ekler
-- Master yönetici atanınca hesap "mülk sahibi" olur (kiracı hesabıysa ve hiçbir eve kiracı olarak bağlı değilse).
-- Mülk sayısı kurumun sözleşmesindeki adetle (organizations.units) sınırlanır; boşsa sınırsız. Master'ın eklediği mülk
-- kuruma bağlanır. Anahtar ekibi (yönetici) sınırı aşabilir: admin_add_property sınırı aşılıp aşılmadığını bildirir.
-- =====================================================================

-- Hesap rolü yalnızca sunucu içi işlemlerle (anahtar.system bayrağı) değişir; kullanıcı kendi rolünü yine değiştiremez.
create or replace function public.guard_profile()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and coalesce(current_setting('anahtar.system', true), '') <> '1' and new.role is distinct from old.role then
    raise exception 'Hesap rolü değiştirilemez' using errcode = '42501';
  end if;
  if auth.uid() is not null and not public.is_admin() and new.extra_trial_days is distinct from old.extra_trial_days then
    raise exception 'Deneme süresi değiştirilemez' using errcode = '42501';
  end if;
  return new;
end $$;

/** Kurumun master yöneticisini mülk sahibi yapar (yalnızca kiracı hesabı ve hiçbir eve kiracı olarak bağlı değilse). */
create or replace function public.org_master_landlord(uid uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform set_config('anahtar.system', '1', true);
  update public.profiles set role = 'landlord'
   where id = uid and role = 'tenant'
     and not exists (select 1 from public.memberships m where m.user_id = uid and m.role = 'tenant');
  perform set_config('anahtar.system', '', true);
end $$;
revoke execute on function public.org_master_landlord(uuid) from public, anon, authenticated;

create or replace function public.org_master_trigger()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.is_master then perform public.org_master_landlord(new.user_id); end if;
  return null;
end $$;
drop trigger if exists org_master_landlord on public.org_members;
create trigger org_master_landlord after insert or update of is_master on public.org_members
  for each row execute function public.org_master_trigger();
-- Mevcut master yöneticiler de mülk sahibi sayılır.
do $$
declare r record;
begin
  for r in select user_id from public.org_members where is_master loop perform public.org_master_landlord(r.user_id); end loop;
end $$;

/** Hesabın master olduğu, sözleşmesi sürüyor ve etkin kurum (yoksa boş satır). */
create or replace function public.master_org(uid uuid)
returns public.organizations language sql stable security definer set search_path = public as $$
  select o.* from public.organizations o join public.org_members m on m.org_id = o.id
   where m.user_id = uid and m.is_master and o.status = 'active' and (o.contract_until is null or o.contract_until >= current_date)
   order by o.created_at limit 1
$$;
revoke execute on function public.master_org(uuid) from public, anon, authenticated;

/** Erişim durumu: kurumun master yöneticisi "kurumsal" pakette sayılır ve mülk sınırı sözleşmedeki adettir. */
create or replace function public.access_state(uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  p public.profiles;
  s public.subscriptions;
  o public.organizations;
  subscribed boolean;
  trial_end timestamptz;
  plan text;
begin
  select * into p from public.profiles where id = uid;
  if p.id is null then return jsonb_build_object('access', false); end if;
  select * into s from public.subscriptions where user_id = uid;
  o := public.master_org(uid);
  subscribed := s.user_id is not null and s.active and (s.expires_at is null or s.expires_at > now());
  trial_end := p.created_at + make_interval(days => public.trial_days() + coalesce(p.extra_trial_days, 0));
  plan := case when o.id is not null then 'kurumsal' when subscribed then public.plan_of(s.product_id) when now() < trial_end then 'trial' else null end;
  return jsonb_build_object(
    'role', p.role,
    -- Etkin bir kurumun yöneticisi kurumun sözleşmesiyle erişir (16. bölüm).
    'access', p.role in ('tenant','team') or subscribed or now() < trial_end
              or exists (select 1 from public.org_members m join public.organizations x on x.id = m.org_id
                         where m.user_id = uid and x.status = 'active' and (x.contract_until is null or x.contract_until >= current_date)),
    'subscribed', subscribed,
    'inTrial', not subscribed and now() < trial_end,
    'trialEnds', trial_end,
    'trialDays', public.trial_days(),
    'plan', plan,
    'units', case when o.id is not null then o.units else public.plan_units(plan) end,
    'org', o.id,
    'expiresAt', s.expires_at,
    'store', s.store,
    'productId', s.product_id,
    'willRenew', coalesce(s.will_renew, false),
    'billingIssue', coalesce(s.billing_issue, false)
  );
end $$;

/** Mülk sınırı: kurumun master yöneticisi için sözleşmedeki adet, diğerleri için paket. Master'ın mülkü kuruma bağlanır. */
create or replace function public.guard_unit_limit()
returns trigger language plpgsql security definer set search_path = public as $$
declare lim int; o public.organizations; n int;
begin
  o := public.master_org(new.owner_id);
  if o.id is not null and new.org_id is null then new.org_id := o.id; end if;
  if auth.uid() is null or public.is_admin() then return new; end if;
  if o.id is not null then
    lim := o.units;
    if lim is not null then
      select count(*) into n from public.properties p where p.org_id = o.id or p.owner_id = new.owner_id;
      if n >= lim then raise exception 'Sözleşme sınırı: en fazla % mülk', lim using errcode = 'EV403'; end if;
    end if;
    return new;
  end if;
  lim := (public.access_state(new.owner_id) ->> 'units')::int;
  if lim is not null and (select count(*) from public.properties where owner_id = new.owner_id) >= lim then
    raise exception 'Paket sınırı: en fazla % mülk', lim using errcode = 'EV403';
  end if;
  return new;
end $$;

/** Anahtar ekibi: bir müşteri (mülk sahibi ya da kurum master yöneticisi) adına mülk ekler.
    p: {name, addr?, prop_type?, area?, rent?, due_day?, aidat?, deposit?, start_date?, contract_end?}.
    Sözleşme / paket sınırını aşabilir; dönen "over" aşıldığını bildirir (ekran uyarır). */
create or replace function public.admin_add_property(owner_uid uuid, p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  r text;
  nm text := btrim(coalesce(p ->> 'name', ''));
  pid text;
  o public.organizations;
  lim int;
  n int;
  sd date := coalesce(nullif(p ->> 'start_date', '')::date, current_date);
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  select role into r from public.profiles where id = owner_uid;
  if r is null then raise exception 'Hesap bulunamadı' using errcode = 'P0002'; end if;
  if r <> 'landlord' then raise exception 'Bu hesap mülk sahibi hesabı değil' using errcode = '22023'; end if;
  if length(nm) < 2 then raise exception 'Mülk adını yaz' using errcode = '22023'; end if;
  insert into public.properties (owner_id, name, addr, prop_type, area, rent, due_day, aidat, deposit, start_date, contract_end)
  values (owner_uid, nm, left(coalesce(p ->> 'addr', ''), 300), coalesce(nullif(p ->> 'prop_type', ''), 'Konut'),
          nullif(p ->> 'area', '')::numeric, coalesce(nullif(p ->> 'rent', '')::numeric, 0), coalesce(nullif(p ->> 'due_day', '')::int, 1),
          coalesce(nullif(p ->> 'aidat', '')::numeric, 0), coalesce(nullif(p ->> 'deposit', '')::numeric, 0), sd,
          coalesce(nullif(p ->> 'contract_end', '')::date, (sd + interval '1 year')::date))
  returning id into pid;
  o := public.master_org(owner_uid);
  if o.id is not null then
    lim := o.units;
    select count(*) into n from public.properties x where x.org_id = o.id or x.owner_id = owner_uid;
  else
    lim := (public.access_state(owner_uid) ->> 'units')::int;
    select count(*) into n from public.properties x where x.owner_id = owner_uid;
  end if;
  perform public.audit('property.add', pid, jsonb_build_object('owner', owner_uid, 'name', nm));
  return jsonb_build_object('id', pid, 'count', n, 'limit', lim, 'over', lim is not null and n > lim);
end $$;
grant execute on function public.admin_add_property(uuid, jsonb) to authenticated;

-- =====================================================================
-- 21. Mülk başına abonelik: adet ürün kimliğinden, SMS yalnız Profesyonel ve Kurumsal, yenileme öncesi hatırlatma, kartlı deneme
-- Ürün kimliği: tek_3_aylik, bes_5_yillik … (paket_adet_dönem; adet 1-9). Satın alınan adet mülk sınırıdır.
-- Eski kimlikler (evim_aylik, tek, bes…) adet taşımaz; paketin varsayılan sınırı (9) uygulanır.
-- =====================================================================

/** Ürün kimliğinden satın alınan mülk adedi (1-9); biçim tutmuyorsa null. */
create or replace function public.product_units(product text)
returns int language sql immutable as $$
  select case when product ~ '^(tek|bes)_[1-9]_(aylik|yillik)$' then substring(product from '^(?:tek|bes)_([1-9])_')::int end
$$;

-- Paketin varsayılan (adet bilinmeyen) sınırı: Başlangıç ve Profesyonel en çok 9 mülk; deneme 5; Kurumsal ve diğerleri sınırsız.
create or replace function public.plan_units(plan text)
returns int language sql immutable as $$
  select case plan when 'tek' then 9 when 'bes' then 9 when 'trial' then 5 else null end
$$;

/** Kartsız deneme kapatıldığında geçerli kesim zamanı: bu zamandan sonra açılan hesaplara uygulama içi (kartsız) deneme verilmez;
    deneme yalnızca mağaza / ödeme aboneliğinin ücretsiz ayıdır. Boşsa özellik kapalıdır (mevcut davranış).
    Açmak için: alter database postgres set anahtar.card_trial_from = '2026-12-01T00:00:00Z'; */
create or replace function public.card_trial_from()
returns timestamptz language sql stable as $$
  select nullif(current_setting('anahtar.card_trial_from', true), '')::timestamptz
$$;

create or replace function public.access_state(uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  p public.profiles;
  s public.subscriptions;
  o public.organizations;
  subscribed boolean;
  trial_end timestamptz;
  plan text;
  cf timestamptz := public.card_trial_from();
  card boolean;
begin
  select * into p from public.profiles where id = uid;
  if p.id is null then return jsonb_build_object('access', false); end if;
  select * into s from public.subscriptions where user_id = uid;
  o := public.master_org(uid);
  subscribed := s.user_id is not null and s.active and (s.expires_at is null or s.expires_at > now());
  -- Kartlı deneme: kesimden sonra açılan hesapların uygulama içi denemesi yoktur.
  card := cf is not null and p.created_at >= cf;
  trial_end := case when card then null else p.created_at + make_interval(days => public.trial_days() + coalesce(p.extra_trial_days, 0)) end;
  plan := case when o.id is not null then 'kurumsal' when subscribed then public.plan_of(s.product_id)
                when coalesce(now() < trial_end, false) then 'trial' else null end;
  return jsonb_build_object(
    'role', p.role,
    'access', p.role in ('tenant','team') or subscribed or coalesce(now() < trial_end, false)
              or exists (select 1 from public.org_members m join public.organizations x on x.id = m.org_id
                         where m.user_id = uid and x.status = 'active' and (x.contract_until is null or x.contract_until >= current_date)),
    'subscribed', subscribed,
    'inTrial', not subscribed and coalesce(now() < trial_end, false),
    'trialEnds', trial_end,
    'trialDays', public.trial_days(),
    'cardTrial', card,
    'plan', plan,
    'units', case when o.id is not null then o.units
                  when subscribed and public.product_units(s.product_id) is not null then public.product_units(s.product_id)
                  else public.plan_units(plan) end,
    'org', o.id,
    'trialPeriod', coalesce(subscribed and s.period_type in ('trial','intro'), false),
    'expiresAt', s.expires_at,
    'store', s.store,
    'productId', s.product_id,
    'willRenew', coalesce(s.will_renew, false),
    'billingIssue', coalesce(s.billing_issue, false)
  );
end $$;

/** SMS hatırlatması gönderilebilir mi? Ücreti ödeyen mülk sahibinin paketi SMS içermeli (Başlangıç içermez).
    Mülk verilirse mülk sahibinin, yoksa kişinin kendi paketine bakılır. Yalnızca sunucu fonksiyonları çağırır. */
create or replace function public.sms_allowed(uid uuid, pid text default null)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare owner uuid;
begin
  if pid is not null then select owner_id into owner from public.properties where id = pid; end if;
  return coalesce(public.access_state(coalesce(owner, uid)) ->> 'plan', '') in ('bes','kurumsal','trial','pro');
end $$;
revoke execute on function public.sms_allowed(uuid, text) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.sms_allowed(uuid, text) to service_role;
  end if;
end $$;

/** Yenileme / ilk ücret çekimi öncesi hatırlatma: ücretli aboneliği (otomatik yenileyen) ertesi gün yenilenecek ya da
    ücretsiz denemesi ertesi gün bitecek olanlara bildirim düşer; push fonksiyonu bildirimi cihaza ve e-postaya (kullanıcı
    e-postayı kapatmış olsa da) gönderir. Yönetici elle verdiği paketler (store = 'admin') ve iptal edilenler (will_renew = false) hariç. */
create or replace function public.billing_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  with due as (
    select s.user_id, s.product_id, s.period_type, s.store, s.expires_at
      from public.subscriptions s
     where s.active and s.will_renew and coalesce(s.store, '') not in ('admin', 'promotional') and s.expires_at is not null
       and (s.expires_at at time zone 'Europe/Istanbul')::date = today + 1
  ), ins as (
    insert into public.notifications (user_id, title, body, url, tag)
    select d.user_id,
      case when d.period_type in ('trial','intro') then 'Ücretsiz denemen yarın bitiyor' else 'Aboneliğin yarın yenilenecek' end,
      case when d.period_type in ('trial','intro') then 'Yarın ilk ödemen alınacak.' else 'Yarın ödemen alınacak.' end
        || ' Paket: ' || case public.plan_of(d.product_id) when 'tek' then 'Başlangıç' when 'bes' then 'Profesyonel' when 'kurumsal' then 'Kurumsal' else 'Abonelik' end
        || coalesce(' · ' || public.product_units(d.product_id)::text || ' mülk', '')
        || case when d.product_id ~ '_yillik$' then ' · yıllık' when d.product_id ~ '_aylik$' then ' · aylık' else '' end
        || '. İptal etmek istersen ' || case d.store when 'app_store' then 'App Store' when 'play_store' then 'Google Play' else 'ödeme' end
        || ' abonelik ayarlarından bugün iptal edebilirsin.',
      '/uygulama/ayarlar', 'bill-' || to_char(today + 1, 'YYYYMMDD')
      from due d
    on conflict do nothing
    returning 1
  )
  select count(*) into n from ins;
  return n;
end $$;
revoke execute on function public.billing_reminders(date) from public;

-- pg_cron varsa her gün 09:30 (İstanbul) çalıştır.
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'evim-billing-reminders';
    perform cron.schedule('evim-billing-reminders', '30 6 * * *', 'select public.billing_reminders()');
  end if;
end $$;

-- =====================================================================
-- 22. Hukuki süreç desteği (talep başına ücretli ek hizmet)
--     Mülk sahibi ya da kiracı; kira gecikmesi, kira artışı, tahliye, depozito ve sözleşme konularında
--     talep açar. Hizmet idari takip ve koordinasyondur; anahtar ekibi talebi inceler, ödemeyi alır ve
--     anlaşmalı hukuk bürosuna elle iletir. Talebi yalnız açan kişi ve yöneticiler görür (karşı taraf görmez).
--     Ekibe e-posta: lead-mail fonksiyonu (Database Webhook, legal_requests INSERT).
-- =====================================================================
create sequence if not exists public.legal_requests_no;
create table if not exists public.legal_requests (
  id            uuid primary key default gen_random_uuid(),
  no            bigint not null unique,                 -- guard_legal verir (H-0001)
  user_id       uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  role          text not null check (role in ('landlord','tenant')),
  property_id   text references public.properties(id) on delete set null,
  property_name text not null default '' check (length(property_name) <= 160),
  topic         text not null check (topic in ('gecikme','artis','tahliye','depozito','sozlesme','diger')),
  body          text not null check (length(btrim(body)) between 1 and 4000),
  files         jsonb not null default '[]'::jsonb check (jsonb_typeof(files) = 'array' and jsonb_array_length(files) <= 10),
  context       jsonb not null default '{}'::jsonb,
  contact       jsonb not null default '{}'::jsonb,
  price         numeric(10,2) not null default 3000,
  consent_at    timestamptz not null default now(),
  scope_at      timestamptz not null default now(),
  status        text not null default 'received' check (status in ('received','paid','forwarded','closed','cancelled')),
  reply         text not null default '' check (length(reply) <= 2000),
  paid_at       timestamptz,
  forwarded_at  timestamptz,
  closed_at     timestamptz,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
create index if not exists legal_requests_user on public.legal_requests (user_id, created_at desc);
create index if not exists legal_requests_status on public.legal_requests (status, created_at desc);
-- Ekibin iç notu: kullanıcı görmez.
create table if not exists public.legal_notes (
  request_id uuid primary key references public.legal_requests(id) on delete cascade,
  note       text not null default '' check (length(note) <= 4000),
  updated_at timestamptz not null default now()
);
grant select, insert, update, delete on public.legal_requests, public.legal_notes to authenticated;
grant usage, select on sequence public.legal_requests_no to authenticated;
alter table public.legal_requests enable row level security;
alter table public.legal_notes enable row level security;

drop policy if exists legal_read on public.legal_requests;
drop policy if exists legal_insert on public.legal_requests;
drop policy if exists legal_update on public.legal_requests;
create policy legal_read on public.legal_requests for select to authenticated
  using (user_id = auth.uid() or public.is_admin());
-- Mülk seçildiyse kişi o mülkte bildirdiği rolle üye olmalı (kiracı, mülk sahibinin mülkü adına talep açamaz).
create policy legal_insert on public.legal_requests for insert to authenticated
  with check (user_id = auth.uid() and (property_id is null or public.member_role(property_id) = role
    or (role = 'landlord' and public.is_owner(property_id))));
create policy legal_update on public.legal_requests for update to authenticated
  using (user_id = auth.uid() or public.is_admin()) with check (user_id = auth.uid() or public.is_admin());
drop policy if exists legal_notes_admin on public.legal_notes;
create policy legal_notes_admin on public.legal_notes for all to authenticated
  using (public.is_admin()) with check (public.is_admin());
do $$
begin
  execute 'drop policy if exists not_banned on public.legal_requests';
  execute 'create policy not_banned on public.legal_requests as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned())';
end $$;

-- Kurallar: kullanıcı fiyatı, durumu, yanıtı belirleyemez; yalnız "alındı" durumundaki talebini iptal edebilir.
-- Durum değişince kişiye bildirim düşer (push fonksiyonu e-postaya da taşır), yönetici işlemi kayda geçer.
create or replace function public.guard_legal()
returns trigger language plpgsql security definer set search_path = public as $$
declare adm boolean := public.is_admin();
begin
  if tg_op = 'INSERT' then
    if (select count(*) from public.legal_requests where user_id = new.user_id and created_at > now() - interval '1 day') >= 5 then
      raise exception 'Bugün için talep sınırına ulaştın; ekibimiz açık taleplerinle ilgileniyor.' using errcode = 'P0001';
    end if;
    new.no := nextval('public.legal_requests_no');
    new.price := 3000; new.status := 'received'; new.reply := '';
    new.paid_at := null; new.forwarded_at := null; new.closed_at := null;
    new.consent_at := now(); new.scope_at := now(); new.created_at := now(); new.updated_at := now();
    new.contact := jsonb_build_object(
      'name', coalesce((select name from public.profiles where id = new.user_id), ''),
      'phone', coalesce((select phone from public.profiles where id = new.user_id), ''),
      'email', coalesce((select email from auth.users where id = new.user_id), ''));
    return new;
  end if;
  -- Değişmez alanlar.
  new.id := old.id; new.no := old.no; new.user_id := old.user_id; new.role := old.role; new.property_id := old.property_id;
  new.property_name := old.property_name; new.topic := old.topic; new.body := old.body; new.files := old.files;
  new.context := old.context; new.contact := old.contact; new.consent_at := old.consent_at; new.scope_at := old.scope_at;
  new.created_at := old.created_at;
  if not adm then
    if not (old.status = 'received' and new.status = 'cancelled') then
      raise exception 'Talebi yalnız ekibimiz güncelleyebilir; inceleme başlamadan iptal edebilirsin.' using errcode = 'P0001';
    end if;
    new.price := old.price; new.reply := old.reply;
    new.paid_at := old.paid_at; new.forwarded_at := old.forwarded_at; new.closed_at := old.closed_at;
  end if;
  if new.status is distinct from old.status then
    if new.status in ('paid','forwarded','closed') and new.paid_at is null then new.paid_at := now(); end if;
    if new.status in ('forwarded','closed') and new.forwarded_at is null then new.forwarded_at := now(); end if;
    if new.status in ('closed','cancelled') then new.closed_at := now(); end if;
  end if;
  new.updated_at := now();
  return new;
end $$;
drop trigger if exists guard_legal on public.legal_requests;
create trigger guard_legal before insert or update on public.legal_requests for each row execute function public.guard_legal();

create or replace function public.legal_label(st text)
returns text language sql immutable as $$
  select case st when 'received' then 'Talebin alındı' when 'paid' then 'Ödemen alındı' when 'forwarded' then 'Hukuk bürosuna iletildi'
    when 'closed' then 'Sonuçlandı' when 'cancelled' then 'İptal edildi' else st end
$$;

create or replace function public.legal_after()
returns trigger language plpgsql security definer set search_path = public as $$
declare ref text := 'H-' || lpad(new.no::text, 4, '0');
begin
  if tg_op = 'UPDATE' and public.is_admin() then
    if new.status is distinct from old.status or new.reply is distinct from old.reply then
      insert into public.notifications (user_id, title, body, url)
      values (new.user_id, 'Hukuki destek ' || ref || ': ' || public.legal_label(new.status),
        coalesce(nullif(new.reply, ''), 'Talebinin durumu güncellendi.'), '/uygulama/talepler');
    end if;
    if new.status is distinct from old.status then
      perform public.audit('legal.' || new.status, new.id::text, jsonb_build_object('no', new.no));
    end if;
  end if;
  return new;
end $$;
drop trigger if exists legal_after on public.legal_requests;
create trigger legal_after after update on public.legal_requests for each row execute function public.legal_after();

-- Dosyalar: "hukuk-<kişi>/<dosya>" klasörüne yalnız kişinin kendisi yükler; okuma evim_read kuralıyla (yükleyen ve yönetici).
drop policy if exists legal_files_write on storage.objects;
create policy legal_files_write on storage.objects for insert to authenticated
  with check (bucket_id = 'evim' and (storage.foldername(name))[1] = 'hukuk-' || auth.uid()::text);

-- =====================================================================
-- 23. Hoş geldin e-postası (supabase/functions/welcome)
--     Kişi paneline ilk girdiğinde uygulama welcome fonksiyonunu çağırır; fonksiyon bu iki işlevle kişinin
--     türünü ve paketini okur, gönderimi bir kez kaydeder. İşlevler yalnız sunucu (service role) içindir.
--     Bu bölümden önce açılmış hesaplara gönderilmez (welcome_since).
-- =====================================================================
create table if not exists public.welcome_mail (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  kind    text not null,
  sent_at timestamptz not null default now()
);
alter table public.welcome_mail enable row level security;   -- kural yok: yalnız sunucu yazar ve okur

-- Hoş geldin e-postasının başladığı an: bu tarihten önce açılan hesaplara gitmez.
create or replace function public.welcome_since() returns timestamptz language sql immutable as $$ select timestamptz '2026-10-30 00:00:00+03' $$;

/** E-postanın türü: tenant | team | tek | bes; gönderilmeyecekse skip (eski hesap, kurum hesabı, yönetici).
    Mülk sahibinin paketi: ücretli abonelik > kayıtta seçtiği paket (hesap bilgisi) > ayarlardaki seçim > Başlangıç. */
create or replace function public.welcome_info(uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare p public.profiles; s public.subscriptions; meta jsonb; pick text; kind text; trial timestamptz;
begin
  select * into p from public.profiles where id = uid;
  if p.id is null then return null; end if;
  select * into s from public.subscriptions where user_id = uid;
  select coalesce(raw_user_meta_data, '{}'::jsonb) into meta from auth.users where id = uid;
  if p.created_at < public.welcome_since() or exists (select 1 from public.admins where user_id = uid)
     or exists (select 1 from public.org_members where user_id = uid) then
    kind := 'skip';
  elsif p.role = 'tenant' then kind := 'tenant';
  elsif p.role = 'team' then kind := 'team';
  else
    pick := case when s.active and public.plan_of(s.product_id) in ('tek','bes','kurumsal') then public.plan_of(s.product_id)
                 when meta->>'plan' in ('tek','bes') then meta->>'plan'
                 when p.settings->'planChoice'->>'plan' in ('tek','bes') then p.settings->'planChoice'->>'plan'
                 else 'tek' end;
    kind := case when pick = 'kurumsal' then 'skip' else pick end;
  end if;
  -- Deneme bitişi: mağaza denemesindeyse aboneliğin bitişi, ücretli abonelik yoksa uygulama denemesinin bitişi.
  trial := case when s.active and s.period_type in ('trial','intro') then s.expires_at
                when coalesce(s.active, false) then null
                else p.created_at + make_interval(days => public.trial_days() + coalesce(p.extra_trial_days, 0)) end;
  return jsonb_build_object('kind', kind, 'name', p.name, 'lang', p.lang,
    'email', (select email from auth.users where id = uid), 'trial_ends', case when kind in ('tek','bes') then trial end);
end $$;
revoke execute on function public.welcome_info(uuid) from public, anon, authenticated;

/** Gönderimi bir kez ayırır: ilk çağrıda true, sonrakilerde false. Gönderim başarısız olursa fonksiyon kaydı siler. */
create or replace function public.welcome_claim(uid uuid, k text)
returns boolean language plpgsql security definer set search_path = public as $$
begin
  insert into public.welcome_mail (user_id, kind) values (uid, k) on conflict (user_id) do nothing;
  return found;
end $$;
revoke execute on function public.welcome_claim(uuid, text) from public, anon, authenticated;

-- =====================================================================
-- 24. Hız: yazışmalarda mülk başına son mesajlar
--     Uygulama girişte her mülkün son mesajlarını alır, eskileri isteyince sayfa sayfa yükler. Çağıranın yetkisiyle
--     çalışır (security invoker): satır kuralları (RLS) aynen uygulanır.
-- =====================================================================
create or replace function public.recent_messages(pids text[], lim int default 200)
returns setof public.messages language sql stable as $$
  select m.* from (
    select x.*, row_number() over (partition by x.property_id order by x.at desc) as rn
      from public.messages x where x.property_id = any(pids)
  ) m0 join public.messages m on m.id = m0.id
  where m0.rn <= greatest(1, least(coalesce(lim, 200), 5000))
  order by m.at
$$;
grant execute on function public.recent_messages(text[], int) to authenticated;

-- =====================================================================
-- 25. Uygulama hata kaydı (üretimde beklenmeyen hatalar)
--     Ekran hatası (ErrorBoundary), yakalanmamış hata ve söz (promise) reddi tarayıcıdan/telefondan report_error ile
--     yazılır; yönetici paneli → Hatalar'da gruplanmış görünür. Kişisel veri yazılmaz (yalnız hata metni, ekran yolu,
--     sürüm, platform). Sıklık sınırı: kişi başına saatte 30, oturumsuz ziyaretçilerden toplam saatte 500 kayıt.
-- =====================================================================
create table if not exists public.client_errors (
  id         bigserial primary key,
  at         timestamptz not null default now(),
  user_id    uuid references public.profiles(id) on delete set null,
  route      text not null default '',
  message    text not null default '',
  stack      text not null default '',
  kind       text not null default 'error' check (kind in ('error','rejection','render')),
  platform   text not null default '',
  version    text not null default '',
  agent      text not null default ''
);
create index if not exists client_errors_at on public.client_errors (at desc);
alter table public.client_errors enable row level security;
drop policy if exists client_errors_admin on public.client_errors;
create policy client_errors_admin on public.client_errors for select to authenticated using (public.is_admin());
drop policy if exists client_errors_admin_del on public.client_errors;
create policy client_errors_admin_del on public.client_errors for delete to authenticated using (public.is_admin());

create or replace function public.report_error(p jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is not null and (select count(*) from public.client_errors where user_id = uid and at > now() - interval '1 hour') >= 30 then return; end if;
  if uid is null and (select count(*) from public.client_errors where user_id is null and at > now() - interval '1 hour') >= 500 then return; end if;
  insert into public.client_errors (user_id, route, message, stack, kind, platform, version, agent)
  values (uid, left(coalesce(p->>'route', ''), 200), left(coalesce(p->>'message', ''), 1000), left(coalesce(p->>'stack', ''), 4000),
          case when p->>'kind' in ('error','rejection','render') then p->>'kind' else 'error' end,
          left(coalesce(p->>'platform', ''), 20), left(coalesce(p->>'version', ''), 40), left(coalesce(p->>'agent', ''), 300));
end $$;
revoke execute on function public.report_error(jsonb) from public;
grant execute on function public.report_error(jsonb) to anon, authenticated;

-- =====================================================================
-- 26. Kullanıcı içeriği: bildir ve engelle (App Store 1.2, Google Play kullanıcı içeriği politikası)
--     Kişi aynı mülkteki birinin mesajını, fotoğrafını ya da kendisini bildirir; bildirim yönetici paneli → Şikâyetler'e
--     düşer (24 saat içinde incelenir). Engellenen kişinin mesajlarını engelleyen görmez ve ondan mesaj bildirimi almaz.
-- =====================================================================
create table if not exists public.content_reports (
  id            uuid primary key default gen_random_uuid(),
  reporter      uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  property_id   text references public.properties(id) on delete cascade,
  kind          text not null check (kind in ('message','photo','request','user')),
  ref_id        text not null default '',
  reported_user uuid references public.profiles(id) on delete set null,
  reason        text not null check (reason in ('taciz','uygunsuz','spam','diger')),
  note          text not null default '' check (length(note) <= 1000),
  snapshot      text not null default '' check (length(snapshot) <= 2000),
  status        text not null default 'open' check (status in ('open','done')),
  resolution    text not null default '' check (length(resolution) <= 500),
  created_at    timestamptz not null default now()
);
create index if not exists content_reports_status on public.content_reports (status, created_at desc);
create table if not exists public.user_blocks (
  user_id    uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  blocked    uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, blocked),
  check (user_id <> blocked)
);
grant select, insert, update, delete on public.content_reports, public.user_blocks to authenticated;
alter table public.content_reports enable row level security;
alter table public.user_blocks enable row level security;

drop policy if exists reports_insert on public.content_reports;
drop policy if exists reports_read on public.content_reports;
drop policy if exists reports_admin on public.content_reports;
-- Yalnız üyesi olduğu mülkteki içerik bildirilir; günde en çok 20 bildirim (kötüye kullanım).
create policy reports_insert on public.content_reports for insert to authenticated
  with check (reporter = auth.uid() and status = 'open' and resolution = ''
              and (property_id is null or public.is_member(property_id))
              and (select count(*) from public.content_reports r where r.reporter = auth.uid() and r.created_at > now() - interval '1 day') < 20);
create policy reports_read on public.content_reports for select to authenticated
  using (reporter = auth.uid() or public.is_admin());
create policy reports_admin on public.content_reports for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

drop policy if exists blocks_own on public.user_blocks;
create policy blocks_own on public.user_blocks for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
do $$
begin
  execute 'drop policy if exists not_banned on public.content_reports';
  execute 'create policy not_banned on public.content_reports as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned())';
end $$;

-- Engellenen kişinin mesajları görünmez (yönetici ve sistem mesajları hariç).
drop policy if exists messages_select on public.messages;
create policy messages_select on public.messages for select to authenticated
  using (public.is_member(property_id) and public.member_role(property_id) <> 'accountant'
         and (by_user is null or from_role = 'system'
              or not exists (select 1 from public.user_blocks b where b.user_id = auth.uid() and b.blocked = messages.by_user)));

-- Mesaj bildirimi: gönderenin engellediği değil, gönderenini engelleyen kişiye gitmez.
create or replace function public.on_message()
returns trigger language plpgsql security definer set search_path = public as $$
declare sender text;
begin
  if new.from_role = 'system' then return new; end if;
  select display_name into sender from public.memberships where property_id = new.property_id and user_id = new.by_user;
  insert into public.notifications (user_id, property_id, title, body, url)
  select m.user_id, new.property_id, coalesce(nullif(sender, ''), 'Yeni mesaj'), left(coalesce(nullif(new.body, ''), 'Fotoğraf gönderdi'), 240),
         case when m.role = 'tenant' then '#/kiraci/mesajlar' else '#/mulk-sahibi/mulk/' || new.property_id || '/mesaj' end
    from public.memberships m
   where m.property_id = new.property_id and m.user_id <> coalesce(new.by_user, '00000000-0000-0000-0000-000000000000'::uuid)
     and not exists (select 1 from public.user_blocks b where b.user_id = m.user_id and b.blocked = new.by_user)
  on conflict do nothing;
  return new;
end $$;

-- Yönetici bildirime karar verince bildiren kişiye haber verilir ve işlem kaydına yazılır.
create or replace function public.report_after()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if public.is_admin() and new.status = 'done' and old.status is distinct from 'done' then
    insert into public.notifications (user_id, property_id, title, body, url)
    values (new.reporter, new.property_id, 'Bildirimin incelendi', coalesce(nullif(new.resolution, ''), 'Teşekkürler; ekibimiz gerekli işlemi yaptı.'), '/uygulama');
    perform public.audit('report.done', new.id::text, jsonb_build_object('kind', new.kind, 'resolution', new.resolution));
  end if;
  return new;
end $$;
drop trigger if exists report_after on public.content_reports;
create trigger report_after after update on public.content_reports for each row execute function public.report_after();

-- =====================================================================
-- 27. Talep akışı: kiracı teklif ve fatura ekler, mesajdan talebe bağlantı
-- =====================================================================
-- Mesaj, bir talebe bağlı olabilir (talep kartı ve talep sistem mesajları); dokununca talep açılır.
alter table public.messages add column if not exists req_id text;

-- Kiracının teklif listesinde yapabileceği değişiklik: yalnız kendi (by = 'tenant') ve seçilmemiş teklifleri
-- ekleyebilir, değiştirebilir, silebilir. Geri kalan teklifler (mülk sahibinin, seçilmiş olanlar) aynen kalmalı.
create or replace function public.quotes_tenant_ok(o jsonb, n jsonb)
returns boolean language sql immutable as $$
  select coalesce((select jsonb_agg(e order by i) from jsonb_array_elements(coalesce(o, '[]'::jsonb)) with ordinality t(e, i)
                   where not (coalesce(e ->> 'by', '') = 'tenant' and coalesce((e ->> 'chosen')::boolean, false) = false)), '[]'::jsonb)
       = coalesce((select jsonb_agg(e order by i) from jsonb_array_elements(coalesce(n, '[]'::jsonb)) with ordinality t(e, i)
                   where not (coalesce(e ->> 'by', '') = 'tenant' and coalesce((e ->> 'chosen')::boolean, false) = false)), '[]'::jsonb);
$$;

create or replace function public.guard_requests()
returns trigger language plpgsql security definer set search_path = public as $$
declare r text := public.member_role(new.property_id);
begin
  if auth.uid() is null or r in ('landlord','agent','staff') then new.updated_at := now(); return new; end if;
  if r <> 'tenant' then raise exception 'Bu rol talepleri değiştiremez' using errcode = '42501'; end if;
  if new.cost is distinct from old.cost or new.decision is distinct from old.decision then
    raise exception 'Masraf ve kararı yalnızca mülk sahibi değiştirebilir' using errcode = '42501';
  end if;
  if new.quotes is distinct from old.quotes and not public.quotes_tenant_ok(old.quotes, new.quotes) then
    raise exception 'Kiracı yalnızca kendi teklifini ekleyip silebilir; teklifi mülk sahibi seçer' using errcode = '42501';
  end if;
  -- Kiracı fatura ekleyebilir; mülk sahibinin eklediği faturayı değiştiremez.
  if new.invoice is distinct from old.invoice and old.invoice is not null then
    raise exception 'Faturayı yalnızca mülk sahibi değiştirebilir' using errcode = '42501';
  end if;
  if new.status <> old.status and new.status <> 3 then
    raise exception 'Kiracı talebi yalnızca kapatabilir' using errcode = '42501';
  end if;
  new.updated_at := now();
  return new;
end $$;

-- Yeni teklif gelince karşı tarafa bildirim.
create or replace function public.on_request_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  steps text[] := array['Açıldı','Görüldü','İşlemde','Çözüldü'];
  turl  text := '#/kiraci/talepler/' || new.id;
  lurl  text := '#/mulk-sahibi/mulk/' || new.property_id || '/talep?s=talep&id=' || new.id;
begin
  if tg_op = 'INSERT' then
    perform public.notify_members(new.property_id, 'landlord', public.prop_name(new.property_id) || ': yeni talep',
      new.title || case when new.urgency = 'Acil' then ' · Acil' else '' end, turl, lurl);
  elsif new.status <> old.status then
    perform public.notify_members(new.property_id, null, 'Talep güncellendi',
      new.title || ' → ' || steps[new.status + 1], turl, lurl);
  elsif new.cost is distinct from old.cost then
    perform public.notify_members(new.property_id, 'tenant', 'Masraf önerisi',
      new.title || ': masraf ' || new.cost || ' olarak önerildi.', turl, lurl);
  elsif jsonb_array_length(coalesce(new.quotes, '[]'::jsonb)) > jsonb_array_length(coalesce(old.quotes, '[]'::jsonb)) then
    perform public.notify_members(new.property_id, case when public.member_role(new.property_id) = 'tenant' then 'landlord' else 'tenant' end,
      'Yeni teklif', new.title || ': yeni bir usta teklifi eklendi.', turl, lurl);
  end if;
  return new;
end $$;

-- =====================================================================
-- 28. Sektör modülleri panelleri yönetir
--     Kurum panelinde kapalı modülün bölümü görünmez (uygulama: org.js → sectorSections). Varsayılanlar gerçek ihtiyaca
--     göre güncellendi: AVM, depo ve GYO kira artışları (endeksleme), doluluk ve duyuru içerir. Onay akışı ve API yol planında.
--     Mevcut kurumlar hiçbir şey kaybetmesin diye modüllerine yeni varsayılanlar bir kez eklenir (geçiş kaydıyla).
-- =====================================================================
create or replace function public.sector_modules(sec text)
returns text[] language sql immutable as $$
  select case sec
    when 'site'   then array['aidat','gider_dagitim','duyuru','rapor']
    when 'avm'    then array['kira','ortak_gider','ciro_kira','endeksleme','doluluk','duyuru','rapor']
    when 'depo'   then array['kira','ortak_gider','endeksleme','doluluk','duyuru','rapor']
    when 'gyo'    then array['kira','ortak_gider','endeksleme','doluluk','duyuru','rapor']
    else array['kira','rapor'] end
$$;

create table if not exists public.schema_migrations (id text primary key, at timestamptz not null default now());
alter table public.schema_migrations enable row level security;   -- kural yok: yalnız şema betiği yazar

do $$
begin
  if not exists (select 1 from public.schema_migrations where id = '2026-10-sektor-modulleri') then
    update public.organizations o
       set modules = array(select distinct x from unnest(coalesce(o.modules, '{}') || public.sector_modules(o.sector)) x order by 1);
    insert into public.schema_migrations (id) values ('2026-10-sektor-modulleri');
  end if;
end $$;


-- =====================================================================
-- 29. Site daveti (e-posta, WhatsApp, dolu kayıt formu) ve otomatik aidat
--     Yönetim kişiyi ad, telefon ve isteğe bağlı e-postayla ekler; "Davet gönder" e-postayı (site-invite fonksiyonu) gönderir
--     ve WhatsApp'ı hazır mesajla açar. Davet bağlantısı açılınca kayıt formu yönetimin girdiği bilgilerle dolu gelir.
--     Otomatik aidat: ayın seçilen gününde dairelerin aylık aidatı tahakkuk edilir (pg_cron, her gün 09:00 İstanbul);
--     vade günü ayrıca seçilir, hatırlatmalar 18. bölümdeki site_reminders ile gider.
-- =====================================================================
alter table public.site_residents add column if not exists invited_at timestamptz;

/** /katil sayfası (oturumsuz da): kodun sitesi ve dairesi; kullanılmamışsa yönetimin girdiği ad, telefon ve e-posta.
    Kod 8 haneli ve tek kullanımlıktır; kullanılmış kodda kişisel bilgi dönmez. */
create or replace function public.site_invite_info(invite_code text)
returns jsonb language sql stable security definer set search_path = public as $$
  select case when r.user_id is null
    then jsonb_build_object('org', o.name, 'sector', o.sector, 'unit', public.unit_label(r.unit_id), 'role', r.role,
                            'name', r.name, 'phone', r.phone, 'email', r.email, 'used', false)
    else jsonb_build_object('org', o.name, 'unit', public.unit_label(r.unit_id), 'used', true) end
  from public.site_residents r join public.organizations o on o.id = r.org_id
  where r.code = upper(btrim(coalesce(invite_code, ''))) and length(btrim(coalesce(invite_code, ''))) = 8
$$;
grant execute on function public.site_invite_info(text) to anon, authenticated;

/** Davet e-postasının içeriği (site-invite fonksiyonu yöneticinin oturumuyla çağırır): yalnız "Malik ve kiracılar" yetkisi
    olan yönetici, kayıtlı e-postası olan ve henüz katılmamış kişi için. Gönderim zamanı işlenir. */
create or replace function public.site_invite_mail(rid uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.site_residents; o public.organizations;
begin
  select * into r from public.site_residents where id = rid;
  if r.id is null then raise exception 'Kişi bulunamadı' using errcode = 'P0002'; end if;
  if not public.org_can(r.org_id, 'residents.manage') then raise exception 'Davet yetkin yok' using errcode = '42501'; end if;
  if r.user_id is not null then raise exception 'Bu kişi zaten katıldı' using errcode = '22023'; end if;
  if r.email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'E-posta adresi yok' using errcode = '22023'; end if;
  select * into o from public.organizations where id = r.org_id;
  update public.site_residents set invited_at = now() where id = rid;
  return jsonb_build_object('email', r.email, 'name', r.name, 'role', r.role, 'code', r.code, 'org', o.name, 'sector', o.sector,
    'unit', public.unit_label(r.unit_id), 'by', (select name from public.profiles where id = auth.uid()));
end $$;
grant execute on function public.site_invite_mail(uuid) to authenticated;

create table if not exists public.site_auto (
  org_id      uuid primary key references public.organizations(id) on delete cascade,
  enabled     boolean not null default false,
  run_day     int not null default 1 check (run_day between 1 and 28),
  due_day     int not null default 10 check (due_day between 1 and 28),
  start_month text check (start_month is null or start_month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  last_month  text,
  updated_at  timestamptz not null default now()
);
alter table public.site_auto enable row level security;
drop policy if exists sauto_read on public.site_auto;
create policy sauto_read on public.site_auto for select to authenticated using (public.is_org_member(org_id) or public.is_admin());
drop policy if exists sauto_write on public.site_auto;
create policy sauto_write on public.site_auto for all to authenticated
  using (public.org_can(org_id, 'charges.manage')) with check (public.org_can(org_id, 'charges.manage'));

/** Otomatik aidat: günü gelen (ya da kaçırılan) sitelerde o ayın aidatı, aidatı tanımlı her daireye tahakkuk edilir.
    Aynı ay için ikinci çalıştırma bir şey eklemez. Vade: seçilen gün (tahakkuk gününden önceyse sonraki ayın o günü). */
create or replace function public.site_auto_run(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare a record; m text := to_char(today, 'YYYY-MM'); m0 date := date_trunc('month', today)::date; n int := 0; k int;
begin
  for a in select s.* from public.site_auto s join public.organizations o on o.id = s.org_id and o.status = 'active'
           where s.enabled and o.sector = 'site' and extract(day from today) >= s.run_day
             and coalesce(s.last_month, '') < m and m >= coalesce(s.start_month, m) loop
    insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on)
    select a.org_id, u.id, m, 'aidat', '', u.aidat,
           (m0 + (a.due_day - 1) + case when a.due_day < a.run_day then interval '1 month' else interval '0' end)::date
    from public.site_units u where u.org_id = a.org_id and u.aidat > 0
    on conflict (unit_id, month, kind, title) do nothing;
    get diagnostics k = row_count;
    n := n + k;
    update public.site_auto set last_month = m where org_id = a.org_id;
  end loop;
  return n;
end $$;
revoke execute on function public.site_auto_run(date) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-site-auto';
    perform cron.schedule('anahtar-site-auto', '0 6 * * *', 'select public.site_auto_run()');
  end if;
end $$;

-- =====================================================================
-- 30. Anlık güncelleme: Realtime yayın listesi
--     Mesaj, bildirim, talep ve ödeme değişikliklerinin açık ekranlara anında düşmesi için tablolar supabase_realtime
--     yayınındaki yerinde olmalı. Yeniden çalıştırılabilir; eksik olanı ekler.
-- =====================================================================
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['properties','property_shared','memberships','payments','rent_history','requests','messages',
                             'documents','expenses','notifications','reviews','subscriptions'] loop
      if to_regclass('public.' || t) is not null
         and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
end $$;

-- =====================================================================
-- 31. Kiracı davet e-postası (supabase/functions/invite-mail)
--     Mülk sahibi e-postalı kiracı eklediğinde davet kodunu ve hazır doldurulmuş kayıt bağlantısını içeren e-posta gider.
--     Fonksiyon yalnız daveti oluşturan kişinin jetonuyla çalışır; aynı davet 2 dakikada bir kez e-postalanır.
-- =====================================================================
alter table public.invites add column if not exists mailed_at timestamptz;

/** Gönderilecek e-postanın bilgisi ve gönderim hakkı (atomik). Yalnızca sunucu fonksiyonu çağırır.
    Dönüş: null (davet yok, başkasının, kullanılmış ya da e-postasız), {throttled:true} ya da gönderim bilgisi. */
create or replace function public.invite_mail_claim(uid uuid, invite_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare i public.invites; o public.profiles; pname text;
begin
  select * into i from public.invites where code = upper(trim(invite_code)) and created_by = uid for update;
  if not found or i.accepted_by is not null or i.expires_at <= now() or btrim(i.email) = '' or i.role <> 'tenant' then return null; end if;
  if i.mailed_at is not null and i.mailed_at > now() - interval '2 minutes' then return jsonb_build_object('throttled', true); end if;
  update public.invites set mailed_at = now() where code = i.code;
  select * into o from public.profiles where id = uid;
  select name into pname from public.properties where id = i.property_id;
  return jsonb_build_object('code', i.code, 'email', i.email, 'name', i.name, 'owner', coalesce(o.name, ''),
                            'property', coalesce(pname, ''), 'lang', coalesce(o.lang, 'tr'), 'expires', i.expires_at);
end $$;
revoke execute on function public.invite_mail_claim(uuid, text) from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant execute on function public.invite_mail_claim(uuid, text) to service_role;
  end if;
end $$;


-- =====================================================================
-- 32. Yönetici: yasaklanmış hesabı kalıcı sil
--     Yalnızca yönetici, yalnızca önce yasaklanmış (askıdaki) hesabı, kendini ve yöneticileri silemez. Hesap, sahibi olduğu mülkler ve
--     verileri silinir (delete_my_account ile aynı); mesajlardaki gönderen boşalır. İşlem, silinmeden önce denetim kaydına yazılır.
-- =====================================================================
create or replace function public.admin_delete_user(uid uuid, why text default '')
returns void language plpgsql security definer set search_path = public as $$
declare pr public.profiles; mail text; owned int;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if uid = auth.uid() then raise exception 'Kendi hesabını buradan silemezsin' using errcode = '22023'; end if;
  if exists (select 1 from public.admins where user_id = uid) then raise exception 'Yönetici silinemez' using errcode = '22023'; end if;
  select * into pr from public.profiles where id = uid;
  if not found then raise exception 'Kullanıcı bulunamadı' using errcode = 'P0002'; end if;
  if not exists (select 1 from public.bans where user_id = uid) then raise exception 'Önce hesabı yasakla, sonra sil' using errcode = '22023'; end if;
  select email::text into mail from auth.users where id = uid;
  select count(*) into owned from public.properties where owner_id = uid;
  perform public.audit('user.delete', uid::text, jsonb_build_object('email', coalesce(mail, ''), 'name', coalesce(pr.name, ''), 'role', pr.role,
                                                                      'properties', owned, 'reason', coalesce(trim(why), '')));
  update public.messages set by_user = null where by_user = uid;
  delete from auth.users where id = uid;
end $$;
grant execute on function public.admin_delete_user(uuid, text) to authenticated;

-- ===== migration: 20261101124036_davet_tekrar_kullanim.sql =====
-- Davet kodu tek kullanımlık: kullanılmış bir davet, onu kullanan kişi dahil hiç kimse tarafından yeniden kullanılamaz.
-- Önceden aynı kişi kodu tekrar kullanabiliyordu; ekipten çıkarılan ya da rolü/kapsamı düşürülen biri eski davetle
-- eski erişimini geri alabiliyordu, kiracı tarafında da her tekrarda "eve katıldı" sistem mesajı yazılıyordu.
-- Yalnızca accept_invite değişir (tekrar kullanım satırı); tablo, veri ve diğer işlevler aynı kalır.
-- Yeniden çalıştırılabilir: create or replace.

create or replace function public.accept_invite(invite_code text)
returns text language plpgsql security definer set search_path = public as $$
declare
  inv public.invites;
  me  public.profiles;
  pid text;
begin
  select * into me from public.profiles where id = auth.uid();
  if me.id is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.is_banned() then raise exception 'Hesap askıya alındı' using errcode = '42501'; end if;

  select * into inv from public.invites where code = upper(trim(invite_code)) for update;
  if inv.code is null then raise exception 'Davet kodu bulunamadı' using errcode = 'P0002'; end if;
  if inv.accepted_by is not null then raise exception 'Bu davet kullanılmış' using errcode = '22023'; end if;
  if inv.expires_at < now() then raise exception 'Davetin süresi dolmuş' using errcode = '22023'; end if;

  if inv.role = 'tenant' then
    if me.role <> 'tenant' then raise exception 'Bu davet kiracı hesapları içindir' using errcode = '22023'; end if;
    insert into public.memberships (property_id, user_id, role, display_name, phone, email)
    values (inv.property_id, me.id, 'tenant', coalesce(nullif(me.name, ''), inv.name), coalesce(nullif(me.phone, ''), inv.phone),
            coalesce((select email from auth.users where id = me.id), inv.email))
    on conflict (property_id, user_id) do nothing;
    insert into public.messages (id, property_id, from_role, by_user, body)
    values (gen_random_uuid()::text, inv.property_id, 'system', null, me.name || ' eve katıldı');
  else
    if me.role not in ('team','landlord') then raise exception 'Ekip davetleri ekip ya da mülk sahibi hesapları içindir' using errcode = '22023'; end if;
    if me.id = inv.created_by then raise exception 'Kendi davetini kullanamazsın' using errcode = '22023'; end if;
    insert into public.team_members (owner_id, member_id, role, scope) values (inv.created_by, me.id, inv.role, inv.scope)
    on conflict (owner_id, member_id) do update set role = excluded.role,
      scope = case when public.team_members.scope = 'portfolio' then 'portfolio' else excluded.scope end;
    for pid in select id from public.properties
               where owner_id = inv.created_by and (inv.scope = 'portfolio' or id = inv.property_id) loop
      insert into public.memberships (property_id, user_id, role, display_name, email)
      values (pid, me.id, inv.role, me.name, coalesce((select email from auth.users where id = me.id), ''))
      on conflict (property_id, user_id) do update set role = excluded.role where public.memberships.role <> 'landlord';
    end loop;
    perform public.log_activity(inv.property_id, 'team', 'join', me.id::text, jsonb_build_object('role', inv.role, 'scope', inv.scope), inv.created_by);
  end if;

  update public.invites set accepted_by = me.id, accepted_at = now() where code = inv.code;
  return inv.property_id;
end $$;
grant execute on function public.accept_invite(text) to authenticated;

-- ===== migration: 20261101172040_abonelik_adet_sektor.sql =====
-- Yönetici elle paket verirken mülk adedi (Başlangıç/Profesyonel: 1-9, mülk sınırı olur) ve Kurumsal için adet + sektör alınır.
-- Adet ve sektör abonelik satırında saklanır; yönetici listesinde görünür, denetim kaydına yazılır.
-- Başlangıç/Profesyonel: ürün kimliği tek_3_aylik biçimine yazılır, böylece mevcut mülk sınırı (product_units) kendiliğinden uygulanır.
-- Yeniden çalıştırılabilir: if not exists / drop ... if exists / create or replace.

alter table public.subscriptions add column if not exists units int;
alter table public.subscriptions add column if not exists sector text;
alter table public.subscriptions drop constraint if exists subscriptions_units_check;
alter table public.subscriptions add constraint subscriptions_units_check check (units is null or units between 1 and 1000000);
alter table public.subscriptions drop constraint if exists subscriptions_sector_check;
alter table public.subscriptions add constraint subscriptions_sector_check
  check (sector is null or sector in ('site','avm','gyo','depo','emlak','family','diger'));

/** Paket ver (plan: tek | bes | kurumsal) ya da kaldır (plan boş). until boşsa süresiz.
    tek / bes: unit_count 1-9 zorunlu. kurumsal: unit_count ve sec (sektör) zorunlu. */
drop function if exists public.admin_set_plan(uuid, text, timestamptz, text);
drop function if exists public.admin_set_plan(uuid, text, timestamptz, text, int, text);
create or replace function public.admin_set_plan(uid uuid, plan text, until timestamptz, why text, unit_count int default null, sec text default null)
returns void language plpgsql security definer set search_path = public as $$
declare pid text;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if coalesce(plan, '') = '' then
    delete from public.subscriptions where user_id = uid and store = 'admin';
  elsif plan not in ('tek','bes','kurumsal') then
    raise exception 'Geçersiz paket' using errcode = '22023';
  else
    if plan in ('tek','bes') then
      if unit_count is null or unit_count < 1 or unit_count > 9 then
        raise exception 'Mülk adedi 1-9 olmalı' using errcode = '22023';
      end if;
      sec := null;
      pid := plan || '_' || unit_count || '_aylik';
    else
      if unit_count is null or unit_count < 1 or unit_count > 1000000 then
        raise exception 'Mülk adedi gerekli' using errcode = '22023';
      end if;
      if sec is null or sec not in ('site','avm','gyo','depo','emlak','family','diger') then
        raise exception 'Sektör gerekli' using errcode = '22023';
      end if;
      pid := 'kurumsal';
    end if;
    insert into public.subscriptions (user_id, entitlement, product_id, store, expires_at, active, will_renew, units, sector, updated_at)
    values (uid, 'pro', pid, 'admin', until, true, false, unit_count, sec, now())
    on conflict (user_id) do update set product_id = excluded.product_id, store = 'admin', expires_at = excluded.expires_at,
      active = true, will_renew = false, billing_issue = false, units = excluded.units, sector = excluded.sector, updated_at = now();
  end if;
  perform public.audit('plan.set', uid::text, jsonb_build_object('plan', nullif(plan, ''), 'until', until, 'reason', why,
    'units', unit_count, 'sector', sec));
end $$;
grant execute on function public.admin_set_plan(uuid, text, timestamptz, text, int, text) to authenticated;

-- Abonelik listesi: pakette tanımlı mülk adedi (plan_units) ve sektör (plan_sector) da döner.
drop function if exists public.admin_subscriptions();
create or replace function public.admin_subscriptions()
returns table (id uuid, name text, email text, created_at timestamptz, subscribed boolean, in_trial boolean, trial_ends timestamptz,
               extra_days int, plan text, store text, expires_at timestamptz, will_renew boolean, billing_issue boolean,
               banned boolean, units bigint, tenants bigint, choice jsonb, plan_units int, plan_sector text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return query
    select p.id, p.name, u.email::text, p.created_at,
           (a ->> 'subscribed')::boolean, (a ->> 'inTrial')::boolean, (a ->> 'trialEnds')::timestamptz,
           p.extra_trial_days, a ->> 'plan', s.store, s.expires_at, coalesce(s.will_renew, false), coalesce(s.billing_issue, false),
           exists (select 1 from public.bans b where b.user_id = p.id),
           (select count(*) from public.properties pr where pr.owner_id = p.id),
           (select count(*) from public.memberships m join public.properties pr on pr.id = m.property_id
             where pr.owner_id = p.id and m.role = 'tenant'),
           p.settings -> 'planChoice',
           s.units, s.sector
    from public.profiles p
    cross join lateral (select public.access_state(p.id) a) st
    left join auth.users u on u.id = p.id
    left join public.subscriptions s on s.user_id = p.id
    where p.role = 'landlord'
    order by p.created_at desc;
end $$;
grant execute on function public.admin_subscriptions() to authenticated;

-- ===== migration: 20261101195349_eposta_bildirimleri.sql =====
-- Müşteriye e-posta: abonelik olayları (ödeme sorunu, iptal, sona erme), elle paket tanımlama/kaldırma, hesap askıya alma/açma.
-- Hepsi mevcut bildirim hattından gider: notifications satırı → push fonksiyonu → cihaza bildirim + e-posta (Resend).
-- Etiketi bill- ya da acct- ile başlayan bildirimler işlem e-postasıdır: kullanıcı bildirim e-postalarını kapatmış olsa da gider
-- (push fonksiyonunda). Aynı gün aynı etiket bir kez yazılır (notifications_tag_day).
-- Migration eski kodla uyumludur: yalnızca yeni işlev/tetikleyici ekler ve admin_set_plan / admin_set_ban'a bildirim satırı ekler.
-- Yeniden çalıştırılabilir.

-- ---- Ödeme sorunu, iptal, abonelik sona erdi -----------------------------------------------------------------------
-- RevenueCat → billing fonksiyonu subscriptions satırını günceller; değişiklik buradan kullanıcıya haber olur.
-- Yönetici elle verdiği (admin) ve promosyon paketleri hariç: onlar için ayrı bildirim (admin_set_plan) vardır.
create or replace function public.notify_sub_events()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  d   text := to_char(now() at time zone 'Europe/Istanbul', 'YYYYMMDD');
  src text;
begin
  if tg_op <> 'UPDATE' or coalesce(new.store, '') in ('admin', 'promotional') then return new; end if;
  src := case new.store when 'app_store' then 'App Store' when 'play_store' then 'Google Play' else 'ödeme' end;

  if coalesce(new.billing_issue, false) and not coalesce(old.billing_issue, false) then
    insert into public.notifications (user_id, title, body, url, tag)
    values (new.user_id, 'Ödemende sorun var',
            'Aboneliğin için ödeme alınamadı. Erişimin kesilmemesi için ' || src || ' hesabında ödeme yöntemini güncelle.',
            '/uygulama/ayarlar', 'bill-issue-' || d)
    on conflict do nothing;
  end if;

  if coalesce(old.active, false) and not coalesce(new.active, false) then
    insert into public.notifications (user_id, title, body, url, tag)
    values (new.user_id, 'Aboneliğin sona erdi',
            'Ücretli aboneliğin sona erdi. Erişimi sürdürmek için aboneliği yeniden başlatabilirsin; verilerin silinmedi.',
            '/uygulama/ayarlar', 'bill-end-' || d)
    on conflict do nothing;
  elsif coalesce(new.active, false) and coalesce(old.will_renew, false) and not coalesce(new.will_renew, false) then
    insert into public.notifications (user_id, title, body, url, tag)
    values (new.user_id, 'Aboneliğin iptal edildi',
            'Aboneliğin yenilenmeyecek.' || coalesce(' Erişimin ' || to_char(new.expires_at at time zone 'Europe/Istanbul', 'DD.MM.YYYY') || ' tarihine kadar devam eder.', '')
              || ' Fikrini değiştirirsen aboneliği yeniden başlatabilirsin.',
            '/uygulama/ayarlar', 'bill-cancel-' || d)
    on conflict do nothing;
  end if;
  return new;
end $$;
drop trigger if exists notify_sub_events on public.subscriptions;
create trigger notify_sub_events after update on public.subscriptions for each row execute function public.notify_sub_events();

-- ---- Elle paket tanımlama / kaldırma (admin_set_plan) ---------------------------------------------------------------
-- Önceki sürüm (abonelik_adet_sektor) + kullanıcıya bildirim. Kaldırmada yalnızca gerçekten silinen satır için haber verilir.
create or replace function public.admin_set_plan(uid uuid, plan text, until timestamptz, why text, unit_count int default null, sec text default null)
returns void language plpgsql security definer set search_path = public as $$
declare pid text; nm text; gone int;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if coalesce(plan, '') = '' then
    delete from public.subscriptions where user_id = uid and store = 'admin';
    get diagnostics gone = row_count;
    if gone > 0 then
      insert into public.notifications (user_id, title, body, url, tag)
      values (uid, 'Paketin kaldırıldı', 'Hesabına tanımlanan paket kaldırıldı. Sorun olduğunu düşünüyorsan info@anahtar.io adresine yazabilirsin.',
              '/uygulama/ayarlar', 'bill-planoff-' || floor(extract(epoch from clock_timestamp()))::text)
      on conflict do nothing;
    end if;
  elsif plan not in ('tek','bes','kurumsal') then
    raise exception 'Geçersiz paket' using errcode = '22023';
  else
    if plan in ('tek','bes') then
      if unit_count is null or unit_count < 1 or unit_count > 9 then
        raise exception 'Mülk adedi 1-9 olmalı' using errcode = '22023';
      end if;
      sec := null;
      pid := plan || '_' || unit_count || '_aylik';
    else
      if unit_count is null or unit_count < 1 or unit_count > 1000000 then
        raise exception 'Mülk adedi gerekli' using errcode = '22023';
      end if;
      if sec is null or sec not in ('site','avm','gyo','depo','emlak','family','diger') then
        raise exception 'Sektör gerekli' using errcode = '22023';
      end if;
      pid := 'kurumsal';
    end if;
    insert into public.subscriptions (user_id, entitlement, product_id, store, expires_at, active, will_renew, units, sector, updated_at)
    values (uid, 'pro', pid, 'admin', until, true, false, unit_count, sec, now())
    on conflict (user_id) do update set product_id = excluded.product_id, store = 'admin', expires_at = excluded.expires_at,
      active = true, will_renew = false, billing_issue = false, units = excluded.units, sector = excluded.sector, updated_at = now();
    nm := case plan when 'tek' then 'Başlangıç' when 'bes' then 'Profesyonel' else 'Kurumsal' end;
    insert into public.notifications (user_id, title, body, url, tag)
    values (uid, 'Paketin tanımlandı',
            'Hesabına ' || nm || ' paketi tanımlandı · ' || unit_count || ' mülk'
              || case when until is null then ' · süresiz' else ' · bitiş ' || to_char(until at time zone 'Europe/Istanbul', 'DD.MM.YYYY') end || '.',
            '/uygulama/ayarlar', 'bill-plan-' || floor(extract(epoch from clock_timestamp()))::text)
    on conflict do nothing;
  end if;
  perform public.audit('plan.set', uid::text, jsonb_build_object('plan', nullif(plan, ''), 'until', until, 'reason', why,
    'units', unit_count, 'sector', sec));
end $$;
grant execute on function public.admin_set_plan(uuid, text, timestamptz, text, int, text) to authenticated;

-- ---- Hesap askıya alma / yeniden açma (admin_set_ban) ----------------------------------------------------------------
create or replace function public.admin_set_ban(uid uuid, ban boolean, why text default '')
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if uid = auth.uid() then raise exception 'Kendini yasaklayamazsın' using errcode = '22023'; end if;
  if exists (select 1 from public.admins where user_id = uid) then raise exception 'Yönetici yasaklanamaz' using errcode = '22023'; end if;
  if not exists (select 1 from public.profiles where id = uid) then raise exception 'Kullanıcı bulunamadı' using errcode = 'P0002'; end if;
  if ban then
    if coalesce(trim(why), '') = '' then raise exception 'Yasaklama için gerekçe yaz' using errcode = '22023'; end if;
    insert into public.bans (user_id, reason, banned_by) values (uid, trim(why), auth.uid())
    on conflict (user_id) do update set reason = excluded.reason, banned_by = excluded.banned_by, banned_at = now();
  else
    delete from public.bans where user_id = uid;
  end if;
  begin
    update auth.users set banned_until = case when ban then 'infinity'::timestamptz else null end where id = uid;
    if ban then delete from auth.sessions where user_id = uid; end if;
  exception when undefined_column or undefined_table then null;
  end;
  perform public.audit(case when ban then 'user.ban' else 'user.unban' end, uid::text, jsonb_build_object('reason', coalesce(trim(why), '')));
  insert into public.notifications (user_id, title, body, url, tag)
  values (uid,
          case when ban then 'Hesabın askıya alındı' else 'Hesabın yeniden açıldı' end,
          case when ban then 'Hesabın şu gerekçeyle askıya alındı: ' || trim(why) || ' Bir yanlışlık olduğunu düşünüyorsan info@anahtar.io adresine yaz.'
               else 'Hesabın yeniden etkinleştirildi; giriş yapıp kullanmaya devam edebilirsin.' end,
          '/uygulama', (case when ban then 'acct-ban-' else 'acct-unban-' end) || floor(extract(epoch from clock_timestamp()))::text)
  on conflict do nothing;
end $$;
grant execute on function public.admin_set_ban(uuid, boolean, text) to authenticated;

-- ===== migration: 20261101195534_eposta_kuyrugu.sql =====
-- E-posta gönderim kuyruğu: bildirim hattına sığmayan e-postalar için (alıcının hesabı silinmiş ya da henüz hiç olmamış, ya da alıcı ekibimiz).
--   account_deleted   hesabı silinen kişiye "hesabın silindi" (kendisi sildi ya da yönetici sildi)
--   plan_choice       ekibe "şu kullanıcı şu paketi seçti" (satın alma sayfasındaki seçim)
--   org_master_invite kurum yöneticisi olarak davet edilen, henüz hesabı olmayan kişiye davet bağlantısı
-- Satırı Database Webhook (mail_outbox INSERT) mail-send Edge Function'a iletir; fonksiyon Resend ile gönderir ve satırı kapatır.
-- Tabloya yalnızca sunucu (service_role) ve güvenlik tanımlı işlevler yazar/okur; kullanıcı erişemez.
-- Migration eski kodla uyumludur. Yeniden çalıştırılabilir.

create table if not exists public.mail_outbox (
  id         bigserial primary key,
  kind       text not null check (kind in ('account_deleted', 'plan_choice', 'org_master_invite')),
  to_email   text,                                             -- boşsa ekip adresi (LEAD_TO) kullanılır
  lang       text not null default 'tr',
  data       jsonb not null default '{}'::jsonb,
  dedupe     text,                                             -- aynı olay iki kez yazılmaz
  attempts   int not null default 0,
  sent_at    timestamptz,
  error      text,
  created_at timestamptz not null default now(),
  check (to_email is not null or kind = 'plan_choice')
);
create unique index if not exists mail_outbox_dedupe on public.mail_outbox (kind, dedupe) where dedupe is not null;
create index if not exists mail_outbox_pending on public.mail_outbox (created_at) where sent_at is null;
alter table public.mail_outbox enable row level security;      -- kural yok: yalnız sunucu yazar ve okur
revoke all on public.mail_outbox from anon, authenticated;
revoke all on sequence public.mail_outbox_id_seq from anon, authenticated;

-- ---- Sunucu işlevleri (mail-send) -----------------------------------------------------------------------------------
/** Satırı gönderim için ayırır: gönderilmemiş ve 5 denemeyi aşmamışsa deneme sayısını artırıp satırı döner; yoksa boş. */
create or replace function public.mail_claim(rid bigint)
returns public.mail_outbox language plpgsql security definer set search_path = public as $$
declare r public.mail_outbox;
begin
  update public.mail_outbox set attempts = attempts + 1
   where id = rid and sent_at is null and attempts < 5
  returning * into r;
  return r;
end $$;
create or replace function public.mail_done(rid bigint)
returns void language sql security definer set search_path = public as $$
  update public.mail_outbox set sent_at = now(), error = null where id = rid
$$;
create or replace function public.mail_fail(rid bigint, msg text)
returns void language sql security definer set search_path = public as $$
  update public.mail_outbox set error = left(coalesce(msg, ''), 500) where id = rid
$$;
/** Gönderilemeyen (5 dakikadan eski, 5 denemeden az) satırların kimlikleri; mail-send {"sweep":true} ile yeniden dener. */
create or replace function public.mail_retry()
returns setof bigint language sql security definer set search_path = public as $$
  select id from public.mail_outbox where sent_at is null and attempts < 5 and created_at < now() - interval '5 minutes' order by id limit 50
$$;
revoke execute on function public.mail_claim(bigint), public.mail_done(bigint), public.mail_fail(bigint, text), public.mail_retry()
  from public, anon, authenticated;

-- ---- Hesap silindi: kullanıcı kendi silince ve yönetici silince -----------------------------------------------------------
-- Önceki sürümler (baseline / admin_sil) + silinmeden önce kuyruğa e-posta (adres hesapla birlikte gideceği için burada saklanır).
create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public as $$
declare mail text; nm text; lg text;
begin
  if auth.uid() is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  select u.email::text, p.name, coalesce(p.lang, 'tr') into mail, nm, lg
    from auth.users u left join public.profiles p on p.id = u.id where u.id = auth.uid();
  if mail is not null then
    insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
    values ('account_deleted', mail, lg, jsonb_build_object('name', coalesce(nm, ''), 'by', 'self'), auth.uid()::text)
    on conflict do nothing;
  end if;
  update public.messages set by_user = null where by_user = auth.uid();
  delete from auth.users where id = auth.uid();
end $$;
grant execute on function public.delete_my_account() to authenticated;

create or replace function public.admin_delete_user(uid uuid, why text default '')
returns void language plpgsql security definer set search_path = public as $$
declare pr public.profiles; mail text; owned int;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if uid = auth.uid() then raise exception 'Kendi hesabını buradan silemezsin' using errcode = '22023'; end if;
  if exists (select 1 from public.admins where user_id = uid) then raise exception 'Yönetici silinemez' using errcode = '22023'; end if;
  select * into pr from public.profiles where id = uid;
  if not found then raise exception 'Kullanıcı bulunamadı' using errcode = 'P0002'; end if;
  if not exists (select 1 from public.bans where user_id = uid) then raise exception 'Önce hesabı yasakla, sonra sil' using errcode = '22023'; end if;
  select email::text into mail from auth.users where id = uid;
  select count(*) into owned from public.properties where owner_id = uid;
  perform public.audit('user.delete', uid::text, jsonb_build_object('email', coalesce(mail, ''), 'name', coalesce(pr.name, ''), 'role', pr.role,
                                                                      'properties', owned, 'reason', coalesce(trim(why), '')));
  if mail is not null then
    insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
    values ('account_deleted', mail, coalesce(pr.lang, 'tr'),
            jsonb_build_object('name', coalesce(pr.name, ''), 'by', 'admin', 'reason', coalesce(trim(why), '')), uid::text)
    on conflict do nothing;
  end if;
  update public.messages set by_user = null where by_user = uid;
  delete from auth.users where id = uid;
end $$;
grant execute on function public.admin_delete_user(uuid, text) to authenticated;

-- ---- Paket seçimi: ekibe haber ------------------------------------------------------------------------------------------
-- Satın alma sayfasında oturum açmış mülk sahibi paket / adet / dönem seçince (profiles.settings.planChoice) ekibe e-posta.
-- Yalnızca seçim gerçekten değişince (yalnız zaman damgası değişirse değil) ve aynı seçim günde bir kez. Hata kullanıcının
-- profil güncellemesini asla engellemez.
create or replace function public.queue_plan_choice()
returns trigger language plpgsql security definer set search_path = public as $$
declare c jsonb := new.settings -> 'planChoice'; o jsonb := old.settings -> 'planChoice'; mail text; yr boolean;
begin
  if new.role <> 'landlord' or c is null or jsonb_typeof(c) <> 'object' or c ->> 'plan' not in ('tek', 'bes') then return new; end if;
  yr := (c ->> 'yearly') = 'true';
  if o is not null and jsonb_typeof(o) = 'object'
     and (o ->> 'plan', o ->> 'units', coalesce(o ->> 'yearly', 'false')) is not distinct from (c ->> 'plan', c ->> 'units', coalesce(c ->> 'yearly', 'false')) then
    return new;
  end if;
  select email::text into mail from auth.users where id = new.id;
  insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
  values ('plan_choice', null, 'tr',
          jsonb_build_object('user', new.id, 'name', coalesce(new.name, ''), 'email', coalesce(mail, ''), 'plan', c ->> 'plan',
                             'units', left(coalesce(c ->> 'units', ''), 6), 'yearly', yr),
          new.id::text || ':' || (c ->> 'plan') || ':' || coalesce(c ->> 'units', '') || ':' || yr::text || ':' || to_char(now(), 'YYYYMMDD'))
  on conflict do nothing;
  return new;
exception when others then
  return new;
end $$;
drop trigger if exists queue_plan_choice on public.profiles;
create trigger queue_plan_choice after update of settings on public.profiles
  for each row when (old.settings is distinct from new.settings) execute function public.queue_plan_choice();

-- ---- Kurum yöneticisi ----------------------------------------------------------------------------------------------------
-- Önceki sürüm (kurumlar bölümü) + hesabı olana bildirim, hesabı olmayana davet e-postası (kuyruğa).
create or replace function public.admin_org_set_master(oid uuid, mail text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  uid uuid;
  c text;
  oname text;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  select name into oname from public.organizations where id = oid;
  if not found then raise exception 'Kurum bulunamadı' using errcode = 'P0002'; end if;
  mail := lower(btrim(coalesce(mail, '')));
  if mail !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Geçerli bir e-posta adresi yaz.' using errcode = '22023'; end if;
  select id into uid from auth.users where lower(email) = mail;
  if uid is not null and exists (select 1 from public.profiles where id = uid) then
    update public.org_members set is_master = false where org_id = oid and is_master and user_id <> uid;
    insert into public.org_members (org_id, user_id, role_id, is_master) values (oid, uid, null, true)
    on conflict (org_id, user_id) do update set is_master = true, role_id = null;
    perform public.audit('org.master', oid::text, jsonb_build_object('user', uid, 'email', mail));
    insert into public.notifications (user_id, title, body, url, tag)
    values (uid, 'Kurum yöneticisi olarak atandın',
            oname || ' kurumunun yöneticisi oldun. Panelinden ekibi, kişileri ve ayarları yönetebilirsin.',
            '/uygulama', 'acct-org-' || floor(extract(epoch from clock_timestamp()))::text)
    on conflict do nothing;
    return jsonb_build_object('status', 'set', 'user', uid);
  end if;
  delete from public.org_invites where org_id = oid and master and accepted_by is null;
  insert into public.org_invites (org_id, master, email) values (oid, true, mail) returning code into c;
  perform public.audit('org.master_invite', oid::text, jsonb_build_object('email', mail));
  insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
  values ('org_master_invite', mail, 'tr', jsonb_build_object('org', oname, 'code', c), c)
  on conflict do nothing;
  return jsonb_build_object('status', 'invited', 'code', c);
end $$;
grant execute on function public.admin_org_set_master(uuid, text) to authenticated;

-- ===== migration: 20261101214606_kurum_sil.sql =====
-- Kurum silme (yönetici): yalnızca askıdaki (status = 'paused') kurum silinebilir; önce "Askıya al", sonra "Sil".
-- Kurumun rolleri, yöneticileri, davetleri ve sözleşme kayıtları kurumla birlikte silinir (ilişkili tablolar on delete cascade).
-- Kuruma bağlı mülkler SİLİNMEZ: properties.org_id boşalır, mülkler sahibinin hesabında bireysel mülk olarak kalır.
-- İşlem, silinmeden önce denetim kaydına (kurum adı, sektör, yönetici ve mülk sayısı) yazılır.
-- Yeni işlev; eski kodla uyumludur. Yeniden çalıştırılabilir.

create or replace function public.admin_org_delete(oid uuid)
returns void language plpgsql security definer set search_path = public as $$
declare o public.organizations; props int; mem int;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  select * into o from public.organizations where id = oid;
  if not found then raise exception 'Kurum bulunamadı' using errcode = 'P0002'; end if;
  if o.status <> 'paused' then raise exception 'Önce kurumu askıya al, sonra sil' using errcode = '22023'; end if;
  select count(*) into props from public.properties where org_id = oid;
  select count(*) into mem from public.org_members where org_id = oid;
  perform public.audit('org.delete', oid::text, jsonb_build_object('name', o.name, 'sector', o.sector, 'members', mem, 'properties', props));
  delete from public.organizations where id = oid;
end $$;
grant execute on function public.admin_org_delete(uuid) to authenticated;

-- ===== migration: 20261103231123_dekont_dogrudan_mulk_sahibine.sql =====
-- Dekont doğrudan mülk sahibine
-- Kiracının yüklediği kira ve aidat dekontu artık anahtar yöneticisinin denetimine (reviews) düşmez; yüklendiği anda mülk
-- sahibi (ve yetkili ekip) görür, "dekont geldi" bildirimi hemen gider, onay ya da ret kararını mülk sahibi verir.
-- Belge ve fatura denetimi değişmedi.
-- Açıkta kalan dekont denetimleri: bekleyenler onaylanır (mülk sahibi o an görür ve bildirim alır), reddedilmişler silinir
-- (kiracı yeniden yüklediğinde mülk sahibinden gizlenmesin). Eski kodla uyumludur; yeniden çalıştırılabilir.

-- 1. Dekont yüklemesi denetim kaydı açmaz.
create or replace function public.track_payment_review()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  return new;
end $$;

-- 2. "Dekont geldi" bildirimi yükleme anında mülk sahibine (önceden yönetici onayından sonra gidiyordu).
create or replace function public.on_payment_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  pname text := public.prop_name(new.property_id);
  lurl  text := '#/mulk-sahibi/mulk/' || new.property_id || '/odeme';
begin
  if new.status in ('review','partial') and public.member_role(new.property_id) is distinct from 'landlord'
     and (tg_op = 'INSERT'
          or old.status is distinct from new.status
          or new.receipt_path is distinct from old.receipt_path
          or new.receipt_name is distinct from old.receipt_name
          or new.amount is distinct from old.amount) then
    perform public.notify_members(new.property_id, 'landlord', pname || ': dekont geldi',
      new.month || case when new.kind = 'aidat' then ' aidatı' else ' kirası' end
        || ' için ' || public.fmt_tl(coalesce(new.amount, 0)) || ' ödendi.',
      '#/kiraci/odemeler', lurl);
  elsif new.status = 'approved' and (tg_op = 'INSERT' or old.status is distinct from 'approved') then
    perform public.notify_members(new.property_id, 'tenant', 'Ödemen onaylandı',
      new.month || case when new.kind = 'aidat' then ' aidatı' else ' kirası' end || ' onaylandı.', '#/kiraci/odemeler', lurl);
  elsif new.status = 'rejected' and (tg_op = 'INSERT' or old.status is distinct from 'rejected') then
    perform public.notify_members(new.property_id, 'tenant', 'Dekont reddedildi',
      coalesce(new.reject_reason, 'Mülk sahibi dekontu onaylamadı.'), '#/kiraci/odemeler', lurl);
  end if;
  return new;
end $$;

-- 3. Açıkta kalan dekont denetimleri.
update public.reviews set status = 'approved', note = null where kind = 'payment' and status = 'pending';
delete from public.reviews where kind = 'payment' and status = 'rejected';

-- ===== migration: 20261104065604_belge_fatura_denetimsiz.sql =====
-- Belge ve fatura denetimsiz
-- Belgeler (sözleşme, DASK, poliçe…) ve talep faturaları artık anahtar yöneticisinin denetimine (reviews) düşmez: yüklendiği anda
-- mülkün diğer üyeleri görür ve bildirim hemen gider. Kötüye kullanım şikâyetle (content_reports) bildirilir.
-- Dosya değişince eski denetim kaydı silinir (önceden reddedilmiş bir belge ya da fatura yeniden yüklenince gizli kalmasın).
-- Açıkta bekleyen belge ve fatura denetimleri onaylanır (karşı taraf o an görür, bildirim alır); reddedilmişler gizli kalır.
-- Eski kodla uyumludur; yeniden çalıştırılabilir.

create or replace function public.track_document_review()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' or new.path is distinct from old.path or new.name is distinct from old.name then
    delete from public.reviews where kind = 'document' and property_id = new.property_id and ref_id = new.id;
    perform public.notify_members(new.property_id, null, public.prop_name(new.property_id) || ': yeni belge', new.name,
      '#/kiraci/belgeler', '#/mulk-sahibi/mulk/' || new.property_id || '/belge', coalesce(new.uploaded_by, auth.uid()));
  end if;
  return new;
end $$;

create or replace function public.track_invoice_review()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.invoice is null then return new; end if;
  if tg_op = 'INSERT' or (new.invoice -> 'path') is distinct from (old.invoice -> 'path')
     or (new.invoice -> 'amount') is distinct from (old.invoice -> 'amount') then
    delete from public.reviews where kind = 'invoice' and property_id = new.property_id and ref_id = new.id;
    -- Faturayı mülk sahibi ya da (talep akışında) kiracı ekleyebilir: ekleyen dışındaki üyelere gider.
    perform public.notify_members(new.property_id, null, public.prop_name(new.property_id) || ': fatura eklendi',
      coalesce(new.invoice ->> 'name', 'fatura'), '#/kiraci/talepler/' || new.id, '#/mulk-sahibi/mulk/' || new.property_id || '/talep');
  end if;
  return new;
end $$;

update public.reviews set status = 'approved', note = null where kind in ('document', 'invoice') and status = 'pending';

-- ===== migration: 20261104065720_rol_gecisi.sql =====
-- Aynı e-posta birden çok rol taşıyabilir: mülk sahibi (ve ekip) hesabı başka bir mülkte kiracı olabilir.
-- Önceden kiracı davetini yalnız kiracı hesapları kabul edebiliyordu; ev sahibi aynı zamanda kiracıysa ikinci bir hesap açmak gerekiyordu.
-- Yalnızca accept_invite değişir (önceki sürüm: davet_tekrar_kullanim). Kendi mülkünün davetini kullanma engeli eklendi.
-- Yeniden çalıştırılabilir: create or replace.

create or replace function public.accept_invite(invite_code text)
returns text language plpgsql security definer set search_path = public as $$
declare
  inv public.invites;
  me  public.profiles;
  pid text;
begin
  select * into me from public.profiles where id = auth.uid();
  if me.id is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.is_banned() then raise exception 'Hesap askıya alındı' using errcode = '42501'; end if;

  select * into inv from public.invites where code = upper(trim(invite_code)) for update;
  if inv.code is null then raise exception 'Davet kodu bulunamadı' using errcode = 'P0002'; end if;
  if inv.accepted_by is not null then raise exception 'Bu davet kullanılmış' using errcode = '22023'; end if;
  if inv.expires_at < now() then raise exception 'Davetin süresi dolmuş' using errcode = '22023'; end if;

  if inv.role = 'tenant' then
    -- Aynı e-posta birden çok rol taşıyabilir: mülk sahibi ve ekip hesapları da başka bir mülkte kiracı olabilir.
    -- Kendi mülkünün kiracı davetini kullanamaz (kendi evinin kiracısı olamaz).
    if me.id = inv.created_by or exists (select 1 from public.properties where id = inv.property_id and owner_id = me.id) then
      raise exception 'Kendi davetini kullanamazsın' using errcode = '22023';
    end if;
    insert into public.memberships (property_id, user_id, role, display_name, phone, email)
    values (inv.property_id, me.id, 'tenant', coalesce(nullif(me.name, ''), inv.name), coalesce(nullif(me.phone, ''), inv.phone),
            coalesce((select email from auth.users where id = me.id), inv.email))
    on conflict (property_id, user_id) do nothing;
    insert into public.messages (id, property_id, from_role, by_user, body)
    values (gen_random_uuid()::text, inv.property_id, 'system', null, me.name || ' eve katıldı');
  else
    if me.role not in ('team','landlord') then raise exception 'Ekip davetleri ekip ya da mülk sahibi hesapları içindir' using errcode = '22023'; end if;
    if me.id = inv.created_by then raise exception 'Kendi davetini kullanamazsın' using errcode = '22023'; end if;
    insert into public.team_members (owner_id, member_id, role, scope) values (inv.created_by, me.id, inv.role, inv.scope)
    on conflict (owner_id, member_id) do update set role = excluded.role,
      scope = case when public.team_members.scope = 'portfolio' then 'portfolio' else excluded.scope end;
    for pid in select id from public.properties
               where owner_id = inv.created_by and (inv.scope = 'portfolio' or id = inv.property_id) loop
      insert into public.memberships (property_id, user_id, role, display_name, email)
      values (pid, me.id, inv.role, me.name, coalesce((select email from auth.users where id = me.id), ''))
      on conflict (property_id, user_id) do update set role = excluded.role where public.memberships.role <> 'landlord';
    end loop;
    perform public.log_activity(inv.property_id, 'team', 'join', me.id::text, jsonb_build_object('role', inv.role, 'scope', inv.scope), inv.created_by);
  end if;

  update public.invites set accepted_by = me.id, accepted_at = now() where code = inv.code;
  return inv.property_id;
end $$;
grant execute on function public.accept_invite(text) to authenticated;

-- ===== migration: 20261104084117_musteri_temas_notlari.sql =====
-- Müşteri temas notları (yönetici paneli → Müşteri sağlığı)
-- anahtar ekibinin risk listesindeki müşteriyle (mülk sahibi ya da kurum) temasını kaydeder: ne zaman, kim, ne konuşuldu.
-- Yalnız yönetici okur ve yazar; müşteri hiç görmez. Yeni tablo; eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.customer_contacts (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid references public.profiles(id) on delete cascade,
  org_id     uuid references public.organizations(id) on delete cascade,
  note       text not null check (length(btrim(note)) between 1 and 1000),
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  check (user_id is not null or org_id is not null)
);
create index if not exists customer_contacts_user on public.customer_contacts (user_id, created_at desc);
create index if not exists customer_contacts_org on public.customer_contacts (org_id, created_at desc);
alter table public.customer_contacts enable row level security;
drop policy if exists cc_admin on public.customer_contacts;
create policy cc_admin on public.customer_contacts for all to authenticated
  using (public.is_admin()) with check (public.is_admin() and created_by = auth.uid());

-- ===== migration: 20261104084400_kira_gecmisi_belgesi.sql =====
-- Kira geçmişi belgesi
-- Kiracı, bağlı olduğu mülkün onaylanmış kira ödemelerinden bir dönem için belge üretir. Belgenin anlık görüntüsü saklanır ve
-- bir doğrulama koduyla herkese açık doğrulanır (anahtar.io/belge?kod=…): yeni ev sahibi ya da banka belgenin gerçek olduğunu görür.
-- Yalnız onaylı ödemeler girer; mülk sahibi onayı gerekmez. Mülk sahibinin soyadı kısaltılır.
-- Yeni tablo ve işlevler; eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.rent_certificates (
  code        text primary key,
  property_id text not null references public.properties(id) on delete cascade,
  tenant_id   uuid not null references public.profiles(id) on delete cascade,
  from_month  text not null check (from_month ~ '^\d{4}-\d{2}$'),
  to_month    text not null check (to_month ~ '^\d{4}-\d{2}$'),
  data        jsonb not null,
  created_at  timestamptz not null default now()
);
create index if not exists rent_certificates_tenant on public.rent_certificates (tenant_id, created_at desc);
alter table public.rent_certificates enable row level security;
drop policy if exists rc_read on public.rent_certificates;
create policy rc_read on public.rent_certificates for select to authenticated using (tenant_id = auth.uid() or public.is_admin());
-- Yazma yalnız aşağıdaki işlevle (security definer); doğrudan insert/update/delete politikası yok.

/** "Ayşe Yılmaz" → "Ayşe Y." */
create or replace function public.short_name(n text)
returns text language sql immutable as $$
  select case when position(' ' in btrim(coalesce(n, ''))) = 0 then btrim(coalesce(n, ''))
              else regexp_replace(btrim(n), '\s+(\S)\S*$', ' \1.') end
$$;

/** Kiracı belgesini üretir: dönemdeki onaylı kira ödemeleri, zamanında ödenen ay sayısı. Dönen: { code, data }. */
create or replace function public.create_rent_certificate(pid text, from_month text, to_month text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare p public.properties; me public.profiles; landlord text; rows jsonb; c text; d jsonb; n int; ontime int; total numeric;
begin
  if auth.uid() is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.member_role(pid) is distinct from 'tenant' then raise exception 'Yalnız mülkün kiracısı belge alabilir' using errcode = '42501'; end if;
  if from_month !~ '^\d{4}-\d{2}$' or to_month !~ '^\d{4}-\d{2}$' or from_month > to_month then
    raise exception 'Dönem geçersiz' using errcode = '22023';
  end if;
  select * into p from public.properties where id = pid;
  select * into me from public.profiles where id = auth.uid();
  select public.short_name(pr.name) into landlord from public.profiles pr where pr.id = p.owner_id;
  select coalesce(jsonb_agg(jsonb_build_object('month', y.month, 'amount', y.amount, 'paid_on', y.paid_on,
           'on_time', y.paid_on is not null and y.paid_on <= (to_date(y.month, 'YYYY-MM') + (least(greatest(coalesce(p.due_day, 1), 1), 28) - 1)))
           order by y.month), '[]'::jsonb),
         count(*), count(*) filter (where y.paid_on is not null and y.paid_on <= (to_date(y.month, 'YYYY-MM') + (least(greatest(coalesce(p.due_day, 1), 1), 28) - 1))),
         coalesce(sum(y.amount), 0)
    into rows, n, ontime, total
    from public.payments y
   where y.property_id = pid and y.kind = 'kira' and y.status = 'approved' and y.month between from_month and to_month;
  d := jsonb_build_object('tenant', me.name, 'property', p.name, 'addr', p.addr, 'landlord', landlord,
         'from', from_month, 'to', to_month, 'rows', rows, 'months', n, 'on_time', ontime, 'total', total, 'issued_at', now());
  c := upper(substr(md5(gen_random_uuid()::text), 1, 10));
  insert into public.rent_certificates (code, property_id, tenant_id, from_month, to_month, data) values (c, pid, auth.uid(), from_month, to_month, d);
  return jsonb_build_object('code', c, 'data', d);
end $$;
grant execute on function public.create_rent_certificate(text, text, text) to authenticated;

/** Herkese açık doğrulama: kod geçerliyse belgenin anlık görüntüsü (kod 10 hanelidir, tahmin edilemez). */
create or replace function public.verify_rent_certificate(cert text)
returns jsonb language sql stable security definer set search_path = public as $$
  select data || jsonb_build_object('code', code) from public.rent_certificates
   where code = upper(btrim(coalesce(cert, ''))) and length(btrim(coalesce(cert, ''))) = 10
$$;
grant execute on function public.verify_rent_certificate(text) to anon, authenticated;

-- ===== migration: 20261104111206_genel_kurul_yoklama.sql =====
-- Genel kurul ve görüş yoklaması (site yönetimi)
-- Yönetim genel kurul çağrısı yapar (tarih, yer, gündem); malikler katılım ya da vekâlet bildirir. Toplantı paketi
-- (çağrı, hazirun cetveli, vekâletname, gelir-gider özeti) uygulamada yazdırılır.
-- Görüş yoklaması: daire başına tek oy, istenirse arsa payıyla ağırlıklı; bitiş tarihine kadar değiştirilebilir.
-- Yoklama bağlayıcı değildir: Kat Mülkiyeti Kanunu'na göre kararlar genel kurulda alınır ve karar defterine yazılır.
-- Yeni tablolar ve işlevler; eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.site_meetings (
  id         uuid primary key default gen_random_uuid(),
  org_id     uuid not null references public.organizations(id) on delete cascade,
  title      text not null default 'Olağan genel kurul' check (length(btrim(title)) between 2 and 120),
  kind       text not null default 'olagan' check (kind in ('olagan','olaganustu')),
  held_at    timestamptz not null,
  second_at  timestamptz,
  place      text not null default '' check (length(place) <= 200),
  agenda     text[] not null default '{}' check (cardinality(agenda) <= 30),
  minutes    text not null default '' check (length(minutes) <= 20000),
  status     text not null default 'cagrildi' check (status in ('cagrildi','yapildi','iptal')),
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);
create index if not exists site_meetings_org on public.site_meetings (org_id, held_at desc);

create table if not exists public.site_meeting_replies (
  meeting_id uuid not null references public.site_meetings(id) on delete cascade,
  unit_id    uuid not null references public.site_units(id) on delete cascade,
  org_id     uuid not null references public.organizations(id) on delete cascade,
  user_id    uuid references public.profiles(id) on delete set null,
  answer     text not null check (answer in ('katilacak','katilmayacak','vekalet')),
  proxy_name text not null default '' check (length(proxy_name) <= 120),
  updated_at timestamptz not null default now(),
  primary key (meeting_id, unit_id)
);

create table if not exists public.site_polls (
  id         uuid primary key default gen_random_uuid(),
  org_id     uuid not null references public.organizations(id) on delete cascade,
  meeting_id uuid references public.site_meetings(id) on delete set null,
  question   text not null check (length(btrim(question)) between 3 and 300),
  options    text[] not null check (cardinality(options) between 2 and 10),
  weighted   boolean not null default false,
  voters     text not null default 'malik' check (voters in ('malik','herkes')),
  ends_at    timestamptz not null,
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);
create index if not exists site_polls_org on public.site_polls (org_id, created_at desc);

create table if not exists public.site_votes (
  poll_id    uuid not null references public.site_polls(id) on delete cascade,
  unit_id    uuid not null references public.site_units(id) on delete cascade,
  org_id     uuid not null references public.organizations(id) on delete cascade,
  user_id    uuid references public.profiles(id) on delete set null,
  choice     int not null check (choice >= 0),
  updated_at timestamptz not null default now(),
  primary key (poll_id, unit_id)
);

do $$
declare t text;
begin
  foreach t in array array['site_meetings','site_meeting_replies','site_polls','site_votes'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists not_banned on public.%I', t);
    execute format('create policy not_banned on public.%I as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned())', t);
  end loop;
end $$;

-- Toplantı ve yoklama: yönetim ve sitenin sakinleri okur; duyuru yetkisi olan yazar.
drop policy if exists sm_read on public.site_meetings;
create policy sm_read on public.site_meetings for select to authenticated
  using (public.is_org_member(org_id) or public.is_site_resident(org_id) or public.is_admin());
drop policy if exists sm_write on public.site_meetings;
create policy sm_write on public.site_meetings for all to authenticated
  using (public.org_can(org_id, 'announce')) with check (public.org_can(org_id, 'announce'));

drop policy if exists sp_read on public.site_polls;
create policy sp_read on public.site_polls for select to authenticated
  using (public.is_org_member(org_id) or public.is_site_resident(org_id) or public.is_admin());
drop policy if exists sp_write on public.site_polls;
create policy sp_write on public.site_polls for all to authenticated
  using (public.org_can(org_id, 'announce')) with check (public.org_can(org_id, 'announce'));

-- Yanıt ve oy: yönetim hepsini, sakin kendi dairesininkini görür. Yazma yalnız aşağıdaki işlevlerle.
drop policy if exists smr_read on public.site_meeting_replies;
create policy smr_read on public.site_meeting_replies for select to authenticated
  using (public.is_org_member(org_id) or public.site_role(unit_id) is not null or public.is_admin());
drop policy if exists sv_read on public.site_votes;
create policy sv_read on public.site_votes for select to authenticated
  using (public.is_org_member(org_id) or public.site_role(unit_id) is not null or public.is_admin());

/** Malik toplantıya katılımını bildirir (katılacak / katılmayacak / vekâlet verdi). */
create or replace function public.site_meeting_reply(mid uuid, unit uuid, answer text, proxy text default '')
returns void language plpgsql security definer set search_path = public as $$
declare m public.site_meetings;
begin
  select * into m from public.site_meetings where id = mid;
  if m.id is null then raise exception 'Toplantı bulunamadı' using errcode = 'P0002'; end if;
  if public.is_banned() or public.site_role(unit) is distinct from 'malik'
     or not exists (select 1 from public.site_units where id = unit and org_id = m.org_id) then
    raise exception 'Yalnız dairenin maliki yanıt verebilir' using errcode = '42501';
  end if;
  if m.status <> 'cagrildi' then raise exception 'Toplantı kapandı' using errcode = '22023'; end if;
  if answer not in ('katilacak','katilmayacak','vekalet') then raise exception 'Yanıt geçersiz' using errcode = '22023'; end if;
  if answer = 'vekalet' and length(btrim(coalesce(proxy, ''))) < 2 then raise exception 'Vekilin adını yaz' using errcode = '22023'; end if;
  insert into public.site_meeting_replies (meeting_id, unit_id, org_id, user_id, answer, proxy_name, updated_at)
  values (mid, unit, m.org_id, auth.uid(), answer, case when answer = 'vekalet' then left(btrim(proxy), 120) else '' end, now())
  on conflict (meeting_id, unit_id) do update set user_id = excluded.user_id, answer = excluded.answer,
    proxy_name = excluded.proxy_name, updated_at = now();
end $$;
grant execute on function public.site_meeting_reply(uuid, uuid, text, text) to authenticated;

/** Daire adına oy (bitişe kadar değiştirilebilir). Yoklama "malik" ise yalnız malik, "herkes" ise malik ya da kiracı oy verir. */
create or replace function public.site_poll_vote(pid uuid, unit uuid, choice int)
returns void language plpgsql security definer set search_path = public as $$
declare p public.site_polls; r text := public.site_role(unit);
begin
  select * into p from public.site_polls where id = pid;
  if p.id is null then raise exception 'Yoklama bulunamadı' using errcode = 'P0002'; end if;
  if public.is_banned() or r is null or (p.voters = 'malik' and r <> 'malik')
     or not exists (select 1 from public.site_units where id = unit and org_id = p.org_id) then
    raise exception 'Bu daire adına oy veremezsin' using errcode = '42501';
  end if;
  if now() >= p.ends_at then raise exception 'Yoklama bitti' using errcode = '22023'; end if;
  if choice is null or choice < 0 or choice >= cardinality(p.options) then raise exception 'Seçenek geçersiz' using errcode = '22023'; end if;
  insert into public.site_votes (poll_id, unit_id, org_id, user_id, choice, updated_at)
  values (pid, unit, p.org_id, auth.uid(), choice, now())
  on conflict (poll_id, unit_id) do update set user_id = excluded.user_id, choice = excluded.choice, updated_at = now();
end $$;
grant execute on function public.site_poll_vote(uuid, uuid, int) to authenticated;

/** Sonuç: seçenek başına daire sayısı ve arsa payı toplamı; katılım. Yönetim ve sitenin sakinleri görür. */
create or replace function public.site_poll_results(pid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare p public.site_polls; n_units int; total_share numeric; opts jsonb;
begin
  select * into p from public.site_polls where id = pid;
  if p.id is null then return null; end if;
  if not (public.is_org_member(p.org_id) or public.is_site_resident(p.org_id) or public.is_admin()) then
    raise exception 'Yetkin yok' using errcode = '42501';
  end if;
  select count(*), coalesce(sum(u.share), 0) into n_units, total_share from public.site_units u where u.org_id = p.org_id;
  select coalesce(jsonb_agg(jsonb_build_object('label', o.label, 'count', coalesce(v.n, 0), 'share', coalesce(v.s, 0)) order by o.i), '[]'::jsonb)
    into opts
    from unnest(p.options) with ordinality as o(label, i)
    left join (select sv.choice, count(*) n, coalesce(sum(u.share), 0) s
                 from public.site_votes sv join public.site_units u on u.id = sv.unit_id
                where sv.poll_id = pid group by sv.choice) v on v.choice = o.i - 1;
  return jsonb_build_object('units', n_units, 'share', total_share,
    'voted', (select count(*) from public.site_votes where poll_id = pid),
    'voted_share', (select coalesce(sum(u.share), 0) from public.site_votes sv join public.site_units u on u.id = sv.unit_id where sv.poll_id = pid),
    'options', opts, 'closed', now() >= p.ends_at);
end $$;
grant execute on function public.site_poll_results(uuid) to authenticated;

/** Bildirim: çağrı maliklere, yoklama oy verebileceklere gider. */
create or replace function public.on_site_meeting()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.notifications (user_id, title, body, url)
  select distinct r.user_id, 'Genel kurul çağrısı: ' || new.title,
         to_char(new.held_at at time zone 'Europe/Istanbul', 'DD.MM.YYYY HH24:MI') || case when new.place <> '' then ' · ' || new.place else '' end,
         '/uygulama/sitem'
  from public.site_residents r where r.org_id = new.org_id and r.user_id is not null and r.role = 'malik';
  return new;
end $$;
drop trigger if exists on_site_meeting on public.site_meetings;
create trigger on_site_meeting after insert on public.site_meetings for each row execute function public.on_site_meeting();

create or replace function public.on_site_poll()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.notifications (user_id, title, body, url)
  select distinct r.user_id, 'Görüş yoklaması', left(new.question, 240), '/uygulama/sitem'
  from public.site_residents r where r.org_id = new.org_id and r.user_id is not null and (new.voters = 'herkes' or r.role = 'malik');
  return new;
end $$;
drop trigger if exists on_site_poll on public.site_polls;
create trigger on_site_poll after insert on public.site_polls for each row execute function public.on_site_poll();
revoke execute on function public.on_site_meeting(), public.on_site_poll() from public, anon, authenticated;

-- ===== migration: 20261104122856_uygulama_loglari.sql =====
-- Uygulama logları: Edge Function kayıtları, yakalanan istemci hataları, kişisel veri temizliği ve saklama süresi.
-- function_logs: fonksiyonların warn/error kayıtları (yalnız service_role yazar, yalnız yönetici okur ve siler).
-- client_errors: yeni tür 'caught' (uygulamanın yakalayıp sürdürdüğü hatalar: eşitleme, yükleme vb.).
-- log_redact: iki tabloya yazılan metinden e-posta, telefon, jeton ve parolayı temizler (tetikleyiciyle; yazan kim olursa olsun).
-- prune_logs: 90 günden eski kayıtları siler (pg_cron varsa her gece). admin_audit denetim kaydıdır, silinmez.
-- Eski kodla uyumlu: eski istemci 'caught' göndermez; yeni istemci eski işlevde 'error' olarak yazılır. Yeniden çalıştırılabilir.

create or replace function public.log_redact(s text)
returns text language sql immutable set search_path = public as $$
  select regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(coalesce(s, ''),
    '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+', '[e-posta]', 'g'),
    'eyJ[A-Za-z0-9_-]{8,}(\.[A-Za-z0-9_-]+){1,2}', '[jeton]', 'g'),
    '([Bb]earer|[Bb]asic)\s+[A-Za-z0-9._~+/=-]{8,}', '\1 [gizli]', 'g'),
    '(token|secret|password|passwd|parola|sifre|şifre|apikey|api_key|authorization)(["'']?\s*[:=]\s*["'']?)[^\s"''&,;}]+', '\1\2[gizli]', 'gi'),
    '(^|[^0-9])(\+?90[ -]?)?0?5[0-9]{2}[ -]?[0-9]{3}[ -]?[0-9]{2}[ -]?[0-9]{2}($|[^0-9])', '\1[telefon]\3', 'g')
$$;
revoke execute on function public.log_redact(text) from public, anon, authenticated;

create table if not exists public.function_logs (
  id      bigserial primary key,
  at      timestamptz not null default now(),
  fn      text not null default '',
  level   text not null default 'error' check (level in ('warn','error')),
  message text not null default '',
  detail  text not null default ''
);
create index if not exists function_logs_at on public.function_logs (at desc);
alter table public.function_logs enable row level security;
drop policy if exists function_logs_admin on public.function_logs;
create policy function_logs_admin on public.function_logs for select to authenticated using (public.is_admin());
drop policy if exists function_logs_admin_del on public.function_logs;
create policy function_logs_admin_del on public.function_logs for delete to authenticated using (public.is_admin());

create or replace function public.function_logs_clean()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.fn := left(new.fn, 40);
  new.message := left(public.log_redact(new.message), 1000);
  new.detail := left(public.log_redact(new.detail), 4000);
  return new;
end $$;
revoke execute on function public.function_logs_clean() from public, anon, authenticated;
drop trigger if exists function_logs_clean on public.function_logs;
create trigger function_logs_clean before insert on public.function_logs for each row execute function public.function_logs_clean();

create or replace function public.client_errors_clean()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.route := public.log_redact(new.route);
  new.message := public.log_redact(new.message);
  new.stack := public.log_redact(new.stack);
  return new;
end $$;
revoke execute on function public.client_errors_clean() from public, anon, authenticated;
drop trigger if exists client_errors_clean on public.client_errors;
create trigger client_errors_clean before insert on public.client_errors for each row execute function public.client_errors_clean();

-- Daha önce yazılmış kayıtlar da temizlenir.
update public.client_errors set route = public.log_redact(route), message = public.log_redact(message), stack = public.log_redact(stack)
 where (route, message, stack) is distinct from (public.log_redact(route), public.log_redact(message), public.log_redact(stack));

alter table public.client_errors drop constraint if exists client_errors_kind_check;
alter table public.client_errors add constraint client_errors_kind_check check (kind in ('error','rejection','render','caught'));

create or replace function public.report_error(p jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid();
begin
  if uid is not null and (select count(*) from public.client_errors where user_id = uid and at > now() - interval '1 hour') >= 30 then return; end if;
  if uid is null and (select count(*) from public.client_errors where user_id is null and at > now() - interval '1 hour') >= 500 then return; end if;
  insert into public.client_errors (user_id, route, message, stack, kind, platform, version, agent)
  values (uid, left(coalesce(p->>'route', ''), 200), left(coalesce(p->>'message', ''), 1000), left(coalesce(p->>'stack', ''), 4000),
          case when p->>'kind' in ('error','rejection','render','caught') then p->>'kind' else 'error' end,
          left(coalesce(p->>'platform', ''), 20), left(coalesce(p->>'version', ''), 40), left(coalesce(p->>'agent', ''), 300));
end $$;
revoke execute on function public.report_error(jsonb) from public;
grant execute on function public.report_error(jsonb) to anon, authenticated;

create or replace function public.prune_logs(days int default 90)
returns int language plpgsql security definer set search_path = public as $$
declare n int; m int;
begin
  delete from public.client_errors where at < now() - make_interval(days => greatest(days, 1));
  get diagnostics n = row_count;
  delete from public.function_logs where at < now() - make_interval(days => greatest(days, 1));
  get diagnostics m = row_count;
  return n + m;
end $$;
revoke execute on function public.prune_logs(int) from public, anon, authenticated;

-- pg_cron varsa her gece 03:15 (İstanbul, UTC+3).
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-log-prune';
    perform cron.schedule('anahtar-log-prune', '15 0 * * *', 'select public.prune_logs()');
  end if;
end $$;

-- ===== migration: 20261104163712_rapor_alicilari.sql =====
-- Rapor e-postası alıcıları: Başlangıç hariç herkes.
-- report_recipients: Profesyonel ('bes') eklendi (Kurumsal, deneme ve eski 'pro' zaten alıyordu; Başlangıç 'tek' almaz).
-- site_report_recipients: Kurumsal'ın bütün kategorileri (emlak, aile ofisi, diğer dahil). Yönetim raporu birim verisinden
-- üretildiği için hiç birimi olmayan kuruma boş e-posta gitmez.
-- Yalnız işlev gövdeleri değişir; yetkiler korunur, eski kodla uyumlu, yeniden çalıştırılabilir.

create or replace function public.report_recipients(period text)
returns table (user_id uuid, email text, name text, lang text)
language sql stable security definer set search_path = public as $$
  select p.id, u.email::text, p.name, p.lang
    from public.profiles p join auth.users u on u.id = p.id
   where p.role = 'landlord'
     and not exists (select 1 from public.bans b where b.user_id = p.id)
     and (public.access_state(p.id) ->> 'plan') in ('kurumsal', 'bes', 'pro', 'trial')
     and coalesce((p.settings ->> case when period = 'year' then 'reportYearly' else 'reportMonthly' end)::boolean, true)
     and exists (select 1 from public.properties x where x.owner_id = p.id)
$$;

create or replace function public.site_report_recipients()
returns table (org_id uuid, user_id uuid, email text, name text, lang text) language sql stable security definer set search_path = public as $$
  select o.id, p.id, u.email::text, p.name, p.lang
  from public.organizations o
  cross join lateral public.org_people(o.id, 'reports.view') pp(uid)
  join public.profiles p on p.id = pp.uid join auth.users u on u.id = p.id
  where o.status = 'active' and exists (select 1 from public.site_units su where su.org_id = o.id)
    and coalesce((p.settings ->> 'siteReport')::boolean, true)
$$;

-- ===== migration: 20261106175619_otomatik_aidat_varsayilan.sql =====
-- Otomatik aidat varsayılan: aylık aidat kira gibi her ay kendiliğinden yazılır.
-- 1. Mevcut sitelerde açılır (aidat günü, yani son ödeme, ayın 10'u). Kapalı olanlar gelecek aydan başlar ki bu ayın ortasında
--    beklenmedik borç yazılmasın; zaten açık olanlara dokunulmaz.
-- 2. Yeni site (ya da sektörü siteye çevrilen kurum) açık başlar, bu aydan itibaren.
-- Yönetici Aidat ekranından kapatabilir. Yalnız ayar satırları ve bir tetikleyici; eski kodla uyumlu, yeniden çalıştırılabilir
-- (bir kez açılıp sonra yönetici tarafından kapatılan site, migration yeniden çalışınca yeniden açılmaz: auto_default işareti).

alter table public.site_auto add column if not exists auto_default boolean not null default false;

insert into public.site_auto (org_id, enabled, run_day, due_day, start_month, auto_default)
select o.id, true, 1, 10, to_char((date_trunc('month', now() at time zone 'Europe/Istanbul') + interval '1 month')::date, 'YYYY-MM'), true
  from public.organizations o
 where o.sector = 'site'
on conflict (org_id) do nothing;

update public.site_auto s
   set enabled = true, run_day = 1,
       start_month = to_char((date_trunc('month', now() at time zone 'Europe/Istanbul') + interval '1 month')::date, 'YYYY-MM'),
       auto_default = true, updated_at = now()
 where not s.enabled and not s.auto_default
   and exists (select 1 from public.organizations o where o.id = s.org_id and o.sector = 'site');

/** Yeni site ya da sektörü siteye çevrilen kurum: otomatik aidat açık başlar (bu aydan, son ödeme ayın 10'u). */
create or replace function public.site_auto_default()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.sector = 'site' and (tg_op = 'INSERT' or old.sector is distinct from 'site') then
    insert into public.site_auto (org_id, enabled, run_day, due_day, start_month, auto_default)
    values (new.id, true, 1, 10, to_char((now() at time zone 'Europe/Istanbul')::date, 'YYYY-MM'), true)
    on conflict (org_id) do nothing;
  end if;
  return new;
end $$;
revoke execute on function public.site_auto_default() from public, anon, authenticated;
drop trigger if exists site_auto_default on public.organizations;
create trigger site_auto_default after insert or update of sector on public.organizations
  for each row execute function public.site_auto_default();

-- ===== migration: 20261106175935_site_belgeleri.sql =====
-- Site belgeleri: yönetim bütün siteye (işletme projesi, karar defteri, sigorta poliçesi…) ya da tek daireye belge yükler;
-- sakin (malik, kiracı ya da bağlı mülkün kiracısı) yönetime belge gönderir. Dosya site klasöründe (site-<kurum>/…).
-- audience: 'herkes' (sitenin bütün sakinleri), 'daire' (yalnız o dairenin sakinleri), 'yonetim' (sakinden yönetime).
-- site_folder_ok artık bağlı mülkün kiracısını da tanır (site_links): dekont ve belge dosyalarını o da yükleyip açar.
-- Yeni tablo ve işlev gövdesi; eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.site_documents (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null references public.organizations(id) on delete cascade,
  unit_id     uuid references public.site_units(id) on delete cascade,
  audience    text not null default 'herkes' check (audience in ('herkes','daire','yonetim')),
  title       text not null check (length(btrim(title)) between 2 and 160),
  name        text not null default '' check (length(name) <= 200),
  path        text not null check (path ~ '^site-[0-9a-f-]{36}/'),
  uploaded_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now(),
  check ((audience = 'herkes' and unit_id is null) or (audience in ('daire','yonetim') and unit_id is not null))
);
create index if not exists site_documents_org on public.site_documents (org_id, created_at desc);

alter table public.site_documents enable row level security;
drop policy if exists not_banned on public.site_documents;
create policy not_banned on public.site_documents as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());

/** Oturumdaki kişi bu sitenin (ya da bu dairenin) sakini mi? Bağlı mülkün kiracısı dahil. */
create or replace function public.site_linked(oid uuid, unit uuid default null)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.site_links(auth.uid()) l where l.org_id = oid and (unit is null or l.unit_id = unit))
$$;
grant execute on function public.site_linked(uuid, uuid) to authenticated;

drop policy if exists sd_read on public.site_documents;
create policy sd_read on public.site_documents for select to authenticated
  using (public.is_org_member(org_id) or public.is_admin() or uploaded_by = auth.uid()
         or (audience = 'herkes' and public.site_linked(org_id))
         or (audience = 'daire' and public.site_linked(org_id, unit_id)));
drop policy if exists sd_insert on public.site_documents;
create policy sd_insert on public.site_documents for insert to authenticated
  with check (uploaded_by = auth.uid()
    and position('site-' || org_id::text || '/' in path) = 1
    and (unit_id is null or exists (select 1 from public.site_units u where u.id = unit_id and u.org_id = site_documents.org_id))
    and ((audience in ('herkes','daire') and public.org_can(org_id, 'documents.manage'))
         or (audience = 'yonetim' and public.site_linked(org_id, unit_id))));
drop policy if exists sd_delete on public.site_documents;
create policy sd_delete on public.site_documents for delete to authenticated
  using (public.org_can(org_id, 'documents.manage') or uploaded_by = auth.uid());

/** Site klasörü: kurum üyesi ya da sitenin sakini (bağlı mülkün kiracısı dahil). */
create or replace function public.site_folder_ok(folder text)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare oid uuid;
begin
  if folder is null or folder !~ '^site-[0-9a-f-]{36}$' then return false; end if;
  oid := substr(folder, 6)::uuid;
  return public.is_org_member(oid) or public.is_site_resident(oid) or public.site_linked(oid);
end $$;
grant execute on function public.site_folder_ok(text) to authenticated;

/** Bildirim: siteye belge (sakinlere), daireye belge (dairenin sakinlerine), sakinden belge (belge yetkisi olan yönetime). */
create or replace function public.on_site_document()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.audience = 'yonetim' then
    insert into public.notifications (user_id, title, body, url)
    select u, public.unit_label(new.unit_id) || ': yeni belge', new.title, '/uygulama/site/belgeler'
    from public.org_people(new.org_id, 'documents.manage') u where u is distinct from auth.uid();
  else
    insert into public.notifications (user_id, title, body, url)
    select distinct l.uid, 'Yeni belge', new.title, '/uygulama/belgeler'
    from (select r.user_id uid, r.unit_id, r.org_id from public.site_residents r where r.user_id is not null
          union
          select m.user_id, u.id, u.org_id from public.properties p join public.site_units u on u.id = p.site_unit_id
            join public.memberships m on m.property_id = p.id and m.role = 'tenant') l
    where l.org_id = new.org_id and (new.audience = 'herkes' or l.unit_id = new.unit_id) and l.uid is distinct from auth.uid();
  end if;
  return new;
end $$;
revoke execute on function public.on_site_document() from public, anon, authenticated;
drop trigger if exists on_site_document on public.site_documents;
create trigger on_site_document after insert on public.site_documents for each row execute function public.on_site_document();

-- ===== migration: 20261106201417_kur_altyapisi.sql =====
-- Kur altyapısı: TCMB'nin her iş günü açıkladığı dolar ve avro kurları (döviz alış ve döviz satış).
-- Raporlar satış kurunu kullanır (raporda dip notla belirtilir); alış da saklanır ki gerekirse yöntem değiştirilebilsin.
-- Yazma yalnız sunucudan (tufe-sync fonksiyonu, service_role); okuma oturum açmış herkese açık (kamuya açık veri).
-- Hafta sonu ve resmî tatil: o gün kur yoktur, son iş gününün kuru kullanılır (public.fx_rate).
-- tufe-sync her gün çalışır: kur her gün gelir, TÜFE ayda bir değişir (aynı oranı yeniden yazmak zararsızdır).
-- Yeni tablo, yeni işlev ve zamanlama değişikliği; eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.fx_rates (
  day        date not null,
  currency   text not null check (currency in ('USD','EUR')),
  buy        numeric(12,4) check (buy is null or buy > 0),
  sell       numeric(12,4) not null check (sell > 0),
  source     text not null default 'evds' check (source in ('evds','manual')),
  updated_at timestamptz not null default now(),
  primary key (currency, day)
);
alter table public.fx_rates enable row level security;
drop policy if exists fx_read on public.fx_rates;
create policy fx_read on public.fx_rates for select to authenticated using (true);
grant select on public.fx_rates to authenticated;
revoke insert, update, delete on public.fx_rates from anon, authenticated;

/** Bir günün satış kuru (1 birim döviz kaç TL): o gün yoksa (hafta sonu, tatil) o günden önceki son iş günü. TRY → 1.
    Kur hiç yoksa null döner; çağıran "kur bekleniyor" der. */
create or replace function public.fx_rate(cur text, d date)
returns numeric language sql stable set search_path = public as $$
  select case when cur = 'TRY' then 1::numeric
              else (select r.sell from public.fx_rates r where r.currency = cur and r.day <= d order by r.day desc limit 1) end
$$;
grant execute on function public.fx_rate(text, date) to authenticated;

-- tufe-sync zamanlaması (Supabase → Integrations → Cron'da "tufe-sync-aylik"): ayın 3–6'sından her güne.
-- TCMB kurları 15:30'da (12:30 UTC) açıklar; 13:00 UTC'de o günün kuru gelmiş olur. TÜFE de aynı çağrıda güncellenir.
-- İş yoksa (pg_cron yok ya da zamanlama kurulmamış) hiçbir şey yapmaz; komut ve gizli başlık değişmez.
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.alter_job(jobid, schedule := '0 13 * * *') from cron.job where jobname = 'tufe-sync-aylik';
  end if;
end $$;

-- ===== migration: 20261106204331_rapor_dolar_karsiligi.sql =====
-- Rapor e-postasına dolar karşılıkları: site_report artık "usd" (istenen, tahsil edilen, gider, kur farkı, dönem sonu kuru)
-- ve "fx_diff_try" (dövizli sözleşmelerde TL kur farkı) da döndürür. Kurallar uygulamadaki fx-report.js ile aynı:
--   istenen → son ödeme günü (due_on; yoksa ayın son günü), tahsilat → ödeme günü (paid_on; yoksa son ödeme günü),
--   gider → harcama günü; hafta sonu ve tatilde son iş günü (fx_rate). Dövizli sözleşmede sözleşmedeki döviz tutarı esas alınır,
--   tahsil edilen TL'nin ödeme günündeki karşılığıyla fark "kur farkı"dır. Kuru olmayan işlem toplama katılmaz (missing sayılır).
-- Var olan alanlar değişmez (eski e-posta şablonu çalışmaya devam eder); yeni işlev ve işlev gövdesi, yeniden çalıştırılabilir.

/** Dönemin seçilen para birimindeki özeti (site_report içinden çağrılır; doğrudan çağrılamaz). */
create or replace function public.site_report_fx(oid uuid, m0 text, m1 text, d0 date, d1 date, cur text)
returns jsonb language sql stable set search_path = public as $$
  with c as (
    select x.*, coalesce(x.due_on, (to_date(x.month, 'YYYY-MM') + interval '1 month' - interval '1 day')::date) as due,
           case when x.status = 'paid' then x.amount when x.status = 'partial' then x.paid_amount else 0 end as paid,
           (x.currency <> 'TRY' and x.orig_amount is not null and x.amount > 0) as is_fx
    from public.site_charges x where x.org_id = oid and x.month between m0 and m1
  ), r as (
    select c.*, coalesce(c.paid_on, c.due) as pd,
           case when c.amount > 0 then least(1, c.paid / c.amount) else 0 end as share,
           public.fx_rate(cur, c.due) as r_due, public.fx_rate(cur, coalesce(c.paid_on, c.due)) as r_pd,
           case when c.is_fx then public.fx_rate(c.currency, c.due) else 1 end as c_due,
           case when c.is_fx then public.fx_rate(c.currency, coalesce(c.paid_on, c.due)) else 1 end as c_pd
    from c
  ), v as (
    select r.*,
      case when cur = 'TRY' then r.amount when r.is_fx then r.orig_amount * r.c_due / r.r_due else r.amount / r.r_due end as charged,
      case when cur = 'TRY' then r.paid when r.paid = 0 then 0 when r.is_fx then r.orig_amount * r.share * r.c_pd / r.r_pd else r.paid / r.r_pd end as collected,
      case when not r.is_fx or r.paid = 0 then 0 else (r.paid - r.orig_amount * r.share * r.c_pd) / r.r_pd end as diff,
      (r.r_due is null or r.c_due is null or (r.paid > 0 and (r.r_pd is null or r.c_pd is null))) as missing
    from r
  ), e as (
    select x.amount / public.fx_rate(cur, x.spent_on) as total
    from public.site_expenses x where x.org_id = oid and x.spent_on >= d0 and x.spent_on < d1
  )
  select jsonb_build_object(
    'currency', cur,
    'charged', coalesce((select round(sum(charged), 2) from v where not missing), 0),
    'collected', coalesce((select round(sum(collected), 2) from v where not missing), 0),
    'fx_diff', coalesce((select round(sum(diff), 2) from v where not missing), 0),
    'spent', coalesce((select round(sum(total), 2) from e where total is not null), 0),
    'missing', exists (select 1 from v where missing) or exists (select 1 from e where total is null),
    'rate', public.fx_rate(cur, least(d1 - 1, current_date)),
    'rate_day', (select max(day) from public.fx_rates where currency = cur and day <= least(d1 - 1, current_date)))
$$;
revoke execute on function public.site_report_fx(uuid, text, text, date, date, text) from public, anon, authenticated;

/** Dönem raporu (period: month | year; ref: dönemden bir gün): tahakkuk ve tahsilat (türe göre), giderler (kaleme göre),
    bütçe karşılaştırması, borçlular, talepler; dolar karşılıkları (usd) ve TL kur farkı. Yönetimde "Raporlar" yetkisi olan ve report edge fonksiyonu (service_role) çağırır. */
create or replace function public.site_report(oid uuid, period text, ref date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  d0 date := case when period = 'year' then date_trunc('year', ref)::date else date_trunc('month', ref)::date end;
  d1 date := case when period = 'year' then (date_trunc('year', ref) + interval '1 year')::date else (date_trunc('month', ref) + interval '1 month')::date end;
  m0 text := to_char(d0, 'YYYY-MM');
  m1 text := to_char(d1 - 1, 'YYYY-MM');
  yr int := extract(year from d0)::int;
begin
  if auth.uid() is not null and not public.org_can(oid, 'reports.view') and not public.is_admin() then
    raise exception 'Rapor yetkin yok' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'org', (select name from public.organizations where id = oid),
    'sector', (select sector from public.organizations where id = oid),
    'period', period, 'from', d0, 'to', d1 - 1,
    'units', (select count(*) from public.site_units where org_id = oid),
    'charges', (select coalesce(jsonb_agg(x order by x.kind), '[]'::jsonb) from (
        select kind, sum(amount) as charged,
               sum(case when status = 'paid' then amount when status in ('partial') then paid_amount else 0 end) as collected
        from public.site_charges where org_id = oid and month between m0 and m1 group by kind) x),
    'expenses', (select coalesce(jsonb_agg(x order by x.total desc), '[]'::jsonb) from (
        select cat, sum(amount) as total from public.site_expenses where org_id = oid and spent_on >= d0 and spent_on < d1 group by cat) x),
    'budget', (select case when b.org_id is null then null else jsonb_build_object('year', b.year, 'approved_on', b.approved_on,
                 'items', b.items, 'total', (select coalesce(sum((i ->> 'amount')::numeric), 0) from jsonb_array_elements(b.items) i)) end
               from (select 1) one left join public.site_budgets b on b.org_id = oid and b.year = yr),
    'debtors', (select coalesce(jsonb_agg(x order by x.unpaid desc), '[]'::jsonb) from (
        select public.unit_label(unit_id) as unit, sum(amount - case when status = 'partial' then paid_amount else 0 end) as unpaid
        from public.site_charges where org_id = oid and status <> 'paid' and month <= m1
          and (date_trunc('month', to_date(month, 'YYYY-MM')) + interval '1 month')::date <= least(d1, current_date)
        group by unit_id order by 2 desc limit 20) x),
    'requests', jsonb_build_object(
        'opened', (select count(*) from public.site_requests where org_id = oid and created_at >= d0 and created_at < d1),
        'open', (select count(*) from public.site_requests where org_id = oid and status < 3)),
    -- Dolar karşılıkları (rapor_dolar_karsiligi): her işlem kendi gününün TCMB satış kuruyla; TL kur farkı bilgi satırı.
    'usd', public.site_report_fx(oid, m0, m1, d0, d1, 'USD'),
    'fx_diff_try', (public.site_report_fx(oid, m0, m1, d0, d1, 'TRY') ->> 'fx_diff')::numeric);
end $$;
grant execute on function public.site_report(uuid, text, date) to authenticated;

-- ===== migration: 20261106205202_yatirimci_raporu.sql =====
-- Yatırımcı raporu (GYO; AVM ve depoda anahtar yöneticisi açar).
-- 1. Gider türü: "ortak" (ortak alan gideri, kiracıya yansır) ya da "isletme" (işletme gideri). Eski giderler işletme sayılır.
-- 2. Kurumun rapor para birimi (USD | EUR): yatırımcı raporu bu para biriminde hazırlanır; anahtar yöneticisi seçer.
-- 3. "yatirimci" modülü: GYO'da varsayılan açık (mevcut GYO kurumlarına bir kez eklenir); AVM ve depoda yönetici panelinden açılır.
-- 4. Dönem başına yönetimin notu (boşsa raporda bölüm görünmez): "Raporlar" yetkisi olan okur ve yazar.
-- 5. "Mailime gönder": raporun özeti ve bağlantısı oturumdaki kişinin kendi e-postasına (mail_outbox, investor_report).
--    Kişi başına saatte 10 gönderim; özet verisi 8 KB ile sınırlı.
-- Yeni sütunlar varsayılanlı, işlev gövdeleri eski alanları korur: eski kodla uyumlu, yeniden çalıştırılabilir.

alter table public.site_expenses add column if not exists kind text not null default 'isletme';
alter table public.site_expenses drop constraint if exists site_expenses_kind_check;
alter table public.site_expenses add constraint site_expenses_kind_check check (kind in ('isletme','ortak'));

alter table public.organizations add column if not exists report_currency text not null default 'USD';
alter table public.organizations drop constraint if exists organizations_report_currency_check;
alter table public.organizations add constraint organizations_report_currency_check check (report_currency in ('USD','EUR'));

create or replace function public.org_module_list()
returns text[] language sql immutable as $$
  select array['kira','aidat','gider_dagitim','duyuru','ciro_kira','ortak_gider','endeksleme','doluluk','onay_akisi','rapor','api','yatirimci']
$$;
create or replace function public.sector_modules(sec text)
returns text[] language sql immutable as $$
  select case sec
    when 'site'   then array['aidat','gider_dagitim','duyuru','rapor']
    when 'avm'    then array['kira','ortak_gider','ciro_kira','endeksleme','doluluk','duyuru','rapor']
    when 'depo'   then array['kira','ortak_gider','endeksleme','doluluk','duyuru','rapor']
    when 'gyo'    then array['kira','ortak_gider','endeksleme','doluluk','duyuru','rapor','yatirimci']
    else array['kira','rapor'] end
$$;
do $$
begin
  if not exists (select 1 from public.schema_migrations where id = '2026-11-yatirimci-modulu') then
    update public.organizations set modules = array_append(modules, 'yatirimci'), updated_at = now()
     where sector = 'gyo' and not ('yatirimci' = any(modules));
    insert into public.schema_migrations (id) values ('2026-11-yatirimci-modulu');
  end if;
end $$;

create or replace function public.admin_org_save(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  oid uuid := nullif(p ->> 'id', '')::uuid;
  sec text := coalesce(p ->> 'sector', '');
  mods text[];
  lead uuid := nullif(p ->> 'lead_id', '')::uuid;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if sec not in ('site','avm','gyo','depo','emlak','family','diger') then raise exception 'Sektör seç' using errcode = '22023'; end if;
  if length(btrim(coalesce(p ->> 'name', ''))) < 2 then raise exception 'Kurum adını yaz' using errcode = '22023'; end if;
  mods := case when p ? 'modules' then array(select distinct x from jsonb_array_elements_text(p -> 'modules') x order by 1)
               else public.sector_modules(sec) end;
  if exists (select 1 from unnest(mods) x where x <> all(public.org_module_list())) then
    raise exception 'Geçersiz modül' using errcode = '22023';
  end if;
  if coalesce(p ->> 'report_currency', 'USD') not in ('USD','EUR') then raise exception 'Rapor para birimi dolar ya da avro olmalı' using errcode = '22023'; end if;
  if oid is null then
    insert into public.organizations (name, sector, modules, status, units, contract_until, billing, note, lead_id, report_currency)
    values (btrim(p ->> 'name'), sec, mods, coalesce(nullif(p ->> 'status', ''), 'active'), nullif(p ->> 'units', '')::int,
            nullif(p ->> 'contract_until', '')::date, coalesce(p -> 'billing', '{}'::jsonb), coalesce(p ->> 'note', ''), lead,
            coalesce(nullif(p ->> 'report_currency', ''), 'USD'))
    returning id into oid;
    perform public.org_seed_roles(oid, sec);
    if lead is not null then update public.support_requests set status = 'done' where id = lead; end if;
    perform public.audit('org.create', oid::text, jsonb_build_object('name', p ->> 'name', 'sector', sec));
  else
    update public.organizations set name = btrim(p ->> 'name'), sector = sec, modules = mods,
      status = coalesce(nullif(p ->> 'status', ''), status), units = nullif(p ->> 'units', '')::int,
      contract_until = nullif(p ->> 'contract_until', '')::date, billing = coalesce(p -> 'billing', billing),
      note = coalesce(p ->> 'note', note), report_currency = coalesce(nullif(p ->> 'report_currency', ''), report_currency), updated_at = now()
    where id = oid;
    if not found then raise exception 'Kurum bulunamadı' using errcode = 'P0002'; end if;
    perform public.audit('org.update', oid::text, jsonb_build_object('name', p ->> 'name', 'sector', sec, 'status', p ->> 'status'));
  end if;
  return oid;
end $$;
grant execute on function public.admin_org_save(jsonb) to authenticated;

create or replace function public.my_orgs()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', o.id, 'name', o.name, 'sector', o.sector, 'modules', to_jsonb(o.modules), 'status', o.status, 'units', o.units, 'report_currency', o.report_currency,
    'master', m.is_master, 'role', case when r.id is null then null else jsonb_build_object('id', r.id, 'name', r.name) end,
    'perms', to_jsonb(case when m.is_master then public.org_perm_list() else coalesce(r.perms, '{}') end)
  ) order by o.name), '[]'::jsonb)
  from public.org_members m join public.organizations o on o.id = m.org_id left join public.org_roles r on r.id = m.role_id
  where m.user_id = auth.uid()
$$;
grant execute on function public.my_orgs() to authenticated;

create table if not exists public.site_investor_notes (
  org_id     uuid not null references public.organizations(id) on delete cascade,
  period     text not null check (period ~ '^\d{4}(-Q[1-4])?$'),
  note       text not null default '' check (length(note) <= 2000),
  updated_by uuid references public.profiles(id) on delete set null default auth.uid(),
  updated_at timestamptz not null default now(),
  primary key (org_id, period)
);
alter table public.site_investor_notes enable row level security;
drop policy if exists not_banned on public.site_investor_notes;
create policy not_banned on public.site_investor_notes as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());
drop policy if exists sin_all on public.site_investor_notes;
create policy sin_all on public.site_investor_notes for all to authenticated
  using (public.org_can(org_id, 'reports.view') or public.is_admin())
  with check (public.org_can(org_id, 'reports.view'));
grant select, insert, update, delete on public.site_investor_notes to authenticated;

alter table public.mail_outbox drop constraint if exists mail_outbox_kind_check;
alter table public.mail_outbox add constraint mail_outbox_kind_check
  check (kind in ('account_deleted', 'plan_choice', 'org_master_invite', 'investor_report'));

/** "Mailime gönder": yatırımcı raporunun özeti ve bağlantısı oturumdaki kişinin e-postasına. summary: ekranda hesaplanan özet. */
create or replace function public.investor_report_mail(oid uuid, period text, summary jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare mail text; oname text; lng text;
begin
  if auth.uid() is null or not public.org_can(oid, 'reports.view') then raise exception 'Rapor yetkin yok' using errcode = '42501'; end if;
  select name into oname from public.organizations where id = oid and 'yatirimci' = any(modules);
  if not found then raise exception 'Yatırımcı raporu bu kurumda kapalı' using errcode = '42501'; end if;
  if period !~ '^\d{4}(-Q[1-4])?$' then raise exception 'Dönem geçersiz' using errcode = '22023'; end if;
  if summary is null or jsonb_typeof(summary) <> 'object' or length(summary::text) > 8000 then raise exception 'Özet geçersiz' using errcode = '22023'; end if;
  if (select count(*) from public.mail_outbox where kind = 'investor_report' and data ->> 'uid' = auth.uid()::text
        and created_at > now() - interval '1 hour') >= 10 then
    raise exception 'Saatte en çok 10 rapor gönderebilirsin' using errcode = '54000';
  end if;
  select email into mail from auth.users where id = auth.uid();
  if mail is null then raise exception 'E-posta adresin yok' using errcode = '22023'; end if;
  select coalesce(nullif(lang, ''), 'tr') into lng from public.profiles where id = auth.uid();
  insert into public.mail_outbox (kind, to_email, lang, data)
  values ('investor_report', mail, case when lng = 'en' then 'en' else 'tr' end,
          summary || jsonb_build_object('org', oname, 'oid', oid, 'period', period, 'uid', auth.uid()));
end $$;
revoke execute on function public.investor_report_mail(uuid, text, jsonb) from public, anon;
grant execute on function public.investor_report_mail(uuid, text, jsonb) to authenticated;

-- ===== migration: 20261107072343_odeyen_ve_bildirim_ayarlari.sql =====
-- Ödeyen kuralı ve bildirim ayarları (site).
-- 1. Aidatı kim öder: dairede seçilen rol (payer); o rolde hesabı bağlı kimse yoksa diğer rol. Kural tek yerde (site_payer):
--    aidat hatırlatması, sakinin ekranı (my_site_units: payer_effective, pays) ve dekont düğmesi aynı sonucu verir.
--    Evde kiracı yoksa malik dekont yükler ve hatırlatmayı o alır.
-- 2. Yöneticinin bildirim ayarları (profiles.settings; yoksa açık): siteReceipt (dekont geldiğinde), siteRequest (yeni talep),
--    siteLate (geciken daireler özeti). Bugün giden hiçbir bildirim kendiliğinden kesilmez.
-- 3. Geciken daireler özeti: her pazartesi 09:00 (İstanbul), yalnız gecikme varsa; son ödeme gününden 5 gün geçmiş, ödenmemiş
--    tahakkuklar kurum başına tek bildirimde ("3 daire geç ödedi, toplam ₺4.500"). Alıcı: tahakkuk ya da dekont yetkisi olanlar.
-- Yeni işlevler ve işlev gövdeleri; eski kodla uyumlu (my_site_units eski alanları korur), yeniden çalıştırılabilir.

/** Kişi bu bildirimi istiyor mu? Ayar yoksa evet. */
create or replace function public.wants(uid uuid, k text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select (settings ->> k)::boolean from public.profiles where id = uid), true)
$$;
revoke execute on function public.wants(uuid, text) from public, anon, authenticated;

/** Dairede aidatı fiilen kim öder: seçilen rol; o rolde hesabı bağlı kimse yoksa (ve diğer rolde varsa) diğer rol. */
create or replace function public.site_payer(unit uuid)
returns text language sql stable security definer set search_path = public as $$
  with u as (select payer from public.site_units where id = unit),
  roles as (
    select r.role from public.site_residents r where r.unit_id = unit and r.user_id is not null
    union
    select 'kiraci' from public.properties p join public.memberships m on m.property_id = p.id and m.role = 'tenant' where p.site_unit_id = unit
  )
  select case when exists (select 1 from roles where role = u.payer) or not exists (select 1 from roles) then u.payer
              else case u.payer when 'kiraci' then 'malik' else 'kiraci' end end
  from u
$$;
revoke execute on function public.site_payer(uuid) from public, anon, authenticated;

create or replace function public.my_site_units()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'unit_id', u.id, 'org_id', o.id, 'org', o.name, 'sector', o.sector, 'block', u.block, 'no', u.no, 'area', u.area, 'aidat', u.aidat,
    'payer', u.payer, 'role', l.role, 'rent', u.rent,
    'payer_effective', public.site_payer(u.id), 'pays', public.site_payer(u.id) = l.role, 'currency', u.currency, 'turnover_rate', u.turnover_rate,
    'lease_start', u.lease_start, 'lease_end', u.lease_end,
    'property_id', (select p.id from public.properties p where p.site_unit_id = u.id
                     and (p.owner_id = auth.uid() or exists (select 1 from public.memberships m where m.property_id = p.id and m.user_id = auth.uid()))
                     limit 1)) order by o.name, u.block, u.no), '[]'::jsonb)
  from (select unit_id, case when bool_or(role = 'malik') then 'malik' else 'kiraci' end as role
          from public.site_links(auth.uid()) group by unit_id) l
  join public.site_units u on u.id = l.unit_id join public.organizations o on o.id = u.org_id
$$;
grant execute on function public.my_site_units() to authenticated;

create or replace function public.site_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  with due as (
    select c.*, coalesce(c.due_on, (date_trunc('month', to_date(c.month, 'YYYY-MM')) + interval '1 month' - interval '1 day')::date) as last_day,
           u.payer, public.unit_label(c.unit_id) as lbl
    from public.site_charges c join public.site_units u on u.id = c.unit_id
    join public.organizations o on o.id = c.org_id and o.status = 'active'
    where c.status in ('open','partial','rejected')
  ), stage as (
    select d.*, case today - d.last_day when -3 then 'soon' when 0 then 'due' when 5 then 'late' when 15 then 'late2' end as st
    from due d
  ), cand as (
    -- Dairenin hesabı bağlı kişileri: doğrudan kayıtlı malik/kiracı ve bağlı mülkün kiracısı.
    select s.*, x.user_id, x.role from stage s
    join lateral (
      select r.user_id, r.role from public.site_residents r where r.unit_id = s.unit_id and r.user_id is not null
      union
      select m.user_id, 'kiraci' from public.properties p join public.memberships m on m.property_id = p.id and m.role = 'tenant'
       where p.site_unit_id = s.unit_id
    ) x on true
    where s.st is not null
  ), who as (
    -- Ödeyen: dairede seçilen rol (aidatı kim öder); o rolde kimse yoksa diğer rol.
    select c.* from cand c where c.role = public.site_payer(c.unit_id)
  )
  insert into public.notifications (user_id, title, body, url, tag)
  select distinct on (w.user_id, w.id) w.user_id,
         w.lbl || case when w.kind = 'kira' then ': kira ' else ': aidat ' end || case when w.st in ('late','late2') then 'gecikti' else 'günü yaklaşıyor' end,
         to_char(to_date(w.month, 'YYYY-MM'), 'MM.YYYY') || ' ' || public.charge_word(w.kind, w.title)
           || ' ' || public.fmt_tl(w.amount - case when w.status = 'partial' then w.paid_amount else 0 end)
           || case when w.st in ('late','late2') then ', son gün ' || to_char(w.last_day, 'DD.MM.YYYY') || ' idi.' else ', son gün ' || to_char(w.last_day, 'DD.MM.YYYY') || '.' end,
         '/uygulama/sitem', 'aidat-' || w.st || '-' || w.id
  from who w left join public.profiles pr on pr.id = w.user_id
  where coalesce((pr.settings ->> 'remindAidat')::boolean, true)
  on conflict do nothing;
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_reminders(date) from public, anon, authenticated;

create or replace function public.on_site_charge_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare lbl text := public.unit_label(new.unit_id);
begin
  if new.status = 'review' and old.status is distinct from 'review' then
    insert into public.notifications (user_id, title, body, url)
    select u, lbl || ': dekont geldi', new.month || ' ' || public.charge_word(new.kind, new.title)
             || ' için ' || public.fmt_tl(new.paid_amount) || ' ödendi.', '/uygulama/site'
    from public.org_people(new.org_id, 'payments.approve') u where u is distinct from auth.uid()
      and public.wants(u, 'siteReceipt');
  elsif new.status in ('paid','partial','rejected') and old.status = 'review' and new.paid_by is not null then
    insert into public.notifications (user_id, title, body, url)
    values (new.paid_by, case when new.status = 'rejected' then 'Dekont reddedildi' else 'Ödemen onaylandı' end,
            lbl || ' · ' || new.month || case when new.status = 'rejected' then ': ' || coalesce(new.reject_reason, '') else '' end, '/uygulama/sitem');
  end if;
  return new;
end $$;

create or replace function public.on_site_request()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.notifications (user_id, title, body, url)
    select u, coalesce(public.unit_label(new.unit_id) || ': ', '') || 'yeni talep', new.title, '/uygulama/site'
    from public.org_people(new.org_id, 'requests.manage') u where public.wants(u, 'siteRequest');
  elsif (new.status <> old.status or new.reply <> old.reply) and new.user_id is not null then
    insert into public.notifications (user_id, title, body, url)
    values (new.user_id, 'Talebin güncellendi', new.title || case when new.reply <> '' then ': ' || left(new.reply, 200) else '' end, '/uygulama/sitem');
  end if;
  return null;
end $$;

/** Geciken daireler özeti (haftalık): son ödeme gününden 5 gün geçmiş ödenmemiş tahakkuklar, kurum başına tek bildirim. */
create or replace function public.site_late_digest(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  with late as (
    select c.org_id, c.unit_id, c.amount - case when c.status = 'partial' then c.paid_amount else 0 end as left_amount
    from public.site_charges c join public.organizations o on o.id = c.org_id and o.status = 'active'
    where c.status in ('open','partial','rejected')
      and coalesce(c.due_on, (date_trunc('month', to_date(c.month, 'YYYY-MM')) + interval '1 month' - interval '1 day')::date) + 5 < today
  ), per as (
    select l.org_id, count(distinct l.unit_id) as units, sum(l.left_amount) as total from late l group by l.org_id
  ), who as (
    select p.*, x.u from per p
    join lateral (select public.org_people(p.org_id, 'charges.manage') u union select public.org_people(p.org_id, 'payments.approve')) x on true
  )
  insert into public.notifications (user_id, title, body, url, tag)
  select w.u,
         case when o.sector = 'site' then 'Aidatı geciken daireler' else 'Kirası geciken birimler' end,
         o.name || ': ' || w.units || case when o.sector = 'site' then ' daire' else ' birim' end || ' geç ödedi, toplam '
           || public.fmt_tl(w.total) || ' (son ödeme gününden 5 günden fazla geçti).',
         '/uygulama/site/tahakkuk', 'site-late-' || w.org_id || '-' || to_char(today, 'IYYY-IW')
  from who w join public.organizations o on o.id = w.org_id
  where public.wants(w.u, 'siteLate')
  on conflict do nothing;
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_late_digest(date) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-site-late';
    perform cron.schedule('anahtar-site-late', '0 6 * * 1', 'select public.site_late_digest()');
  end if;
end $$;

-- ===== migration: 20261107073355_panel_eposta.sql =====
-- Yönetici panelinden e-posta: "E-posta gönder" düğmesi mailto: yerine panelde yazılan iletiyi sitenin e-posta altyapısıyla
-- (mail_outbox → mail-send) gönderir; yanıt adresi info@anahtar.io (LEAD_TO). Gönderilenler admin_emails'te saklanır, talebin
-- altında "gönderildi" olarak görünür, İşlem kaydı'na düşer; kişiye ya da kuruma gönderildiyse "Son temas" notu da yazılır.
-- Yalnız anahtar yöneticisi çağırır; yönetici başına saatte 30 ileti (yanlışlıkla toplu gönderime karşı).
-- Yeni tablo, yeni işlev ve kuyruk türü; eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.admin_emails (
  id         uuid primary key default gen_random_uuid(),
  to_email   text not null check (to_email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' and length(to_email) <= 200),
  subject    text not null check (length(btrim(subject)) between 1 and 200),
  body       text not null check (length(btrim(body)) between 1 and 10000),
  request_id uuid references public.support_requests(id) on delete set null,
  user_id    uuid references public.profiles(id) on delete set null,
  org_id     uuid references public.organizations(id) on delete set null,
  outbox_id  bigint,
  sent_by    uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);
create index if not exists admin_emails_request on public.admin_emails (request_id, created_at desc);
alter table public.admin_emails enable row level security;
drop policy if exists ae_admin on public.admin_emails;
create policy ae_admin on public.admin_emails for select to authenticated using (public.is_admin());
grant select on public.admin_emails to authenticated;
revoke insert, update, delete on public.admin_emails from anon, authenticated;

alter table public.mail_outbox drop constraint if exists mail_outbox_kind_check;
alter table public.mail_outbox add constraint mail_outbox_kind_check
  check (kind in ('account_deleted', 'plan_choice', 'org_master_invite', 'investor_report', 'admin_message'));

/** Yönetici: e-posta gönderir. p: {to, subject, body, request_id?, user_id?, org_id?}. Gönderim kaydının kimliğini döner. */
create or replace function public.admin_send_email(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  mail text := lower(btrim(coalesce(p ->> 'to', '')));
  subj text := btrim(coalesce(p ->> 'subject', ''));
  msg  text := btrim(coalesce(p ->> 'body', ''));
  req  uuid := nullif(p ->> 'request_id', '')::uuid;
  uid  uuid := nullif(p ->> 'user_id', '')::uuid;
  oid  uuid := nullif(p ->> 'org_id', '')::uuid;
  box  bigint;
  rid  uuid;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if mail !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(mail) > 200 then raise exception 'Geçerli bir e-posta adresi yaz.' using errcode = '22023'; end if;
  if length(subj) < 1 or length(subj) > 200 then raise exception 'Konu yaz (en çok 200 karakter).' using errcode = '22023'; end if;
  if length(msg) < 1 or length(msg) > 10000 then raise exception 'Mesaj yaz (en çok 10.000 karakter).' using errcode = '22023'; end if;
  if (select count(*) from public.admin_emails where sent_by = auth.uid() and created_at > now() - interval '1 hour') >= 30 then
    raise exception 'Saatte en çok 30 e-posta gönderebilirsin.' using errcode = '54000';
  end if;
  insert into public.mail_outbox (kind, to_email, lang, data)
  values ('admin_message', mail, 'tr', jsonb_build_object('subject', subj, 'body', msg))
  returning id into box;
  insert into public.admin_emails (to_email, subject, body, request_id, user_id, org_id, outbox_id)
  values (mail, subj, msg, req, uid, oid, box) returning id into rid;
  if uid is not null or oid is not null then
    insert into public.customer_contacts (user_id, org_id, note) values (uid, oid, left('E-posta gönderildi: ' || subj, 1000));
  end if;
  perform public.audit('email.send', mail, jsonb_build_object('subject', subj, 'request', req, 'user', uid, 'org', oid));
  return rid;
end $$;
revoke execute on function public.admin_send_email(jsonb) from public, anon;
grant execute on function public.admin_send_email(jsonb) to authenticated;

-- ===== migration: 20261107074103_panel_gelir_gider.sql =====
-- Yönetici paneli: genel bakış, büyüme, gelir ve gider.
-- 1. admin_kpis'e eklenen alanlar (eski alanlar aynı; eski ekran yenilerini görmez, bozulmaz):
--    orgRent (kurumların tahsil ettiği kira ve ciro farkı), aidat (bireysel + site aidatı), revenueBase (tahmini gelir için
--    paket / dönem / mülk adedi), orgs (kurum sayısı, sektörler, yönetilen birim, biten sözleşme).
--    Tutarlar TL: bireysel ödemeler TL'dir, kurum tahakkukları dövizliyse tahakkuk anında TL'ye çevrilip saklanır.
-- 2. Gider kayıtları (admin_costs): yalnız anahtar yöneticisi görür; ekleme, düzenleme ve silme İşlem kaydı'na düşer.
--    Tek seferlik, aylık ya da yıllık; para birimi ₺ / $ / € (ekranda o günün TCMB kuruyla TL'ye çevrilir); KDV dahil/hariç ve oranı.
-- Yeni tablo ve işlevler, işlev gövdesi; eski kodla uyumlu, yeniden çalıştırılabilir.

/** Kurum tahakkuklarında bir ayın tahsil edilen tutarı (ödenen ya da kısmi ödenen; TL). */
create or replace function public.admin_collected(kinds text[], m text)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(case when status = 'paid' then amount else paid_amount end), 0)
  from public.site_charges where kind = any(kinds) and month = m and status in ('paid','partial')
$$;
revoke execute on function public.admin_collected(text[], text) from public, anon, authenticated;

create or replace function public.admin_kpis(days int default 30)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  d int := least(greatest(days, 1), 365);
  res jsonb;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  with owners as (
    select p.id, public.access_state(p.id) a,
           exists (select 1 from public.activity x where x.actor = p.id and x.at > now() - interval '30 days') active
    from public.profiles p where p.role = 'landlord'
  )
  select jsonb_build_object(
    'days', d,
    'users', (select jsonb_build_object('total', count(*), 'landlords', count(*) filter (where role = 'landlord'),
                                        'tenants', count(*) filter (where role = 'tenant'), 'team', count(*) filter (where role = 'team'))
              from public.profiles),
    'signups', jsonb_build_object(
       'period', (select count(*) from public.profiles where created_at > now() - make_interval(0, 0, 0, d)),
       'prev', (select count(*) from public.profiles where created_at <= now() - make_interval(0, 0, 0, d)
                                                       and created_at > now() - make_interval(0, 0, 0, 2 * d))),
    'owners', (select jsonb_build_object('total', count(*),
                 'paying', count(*) filter (where (a ->> 'subscribed')::boolean),
                 'trial', count(*) filter (where (a ->> 'inTrial')::boolean),
                 'expiring', count(*) filter (where (a ->> 'inTrial')::boolean and (a ->> 'trialEnds')::timestamptz < now() + interval '7 days'),
                 'active', count(*) filter (where active),
                 'lapsed', count(*) filter (where not (a ->> 'access')::boolean)) from owners),
    'plans', (select coalesce(jsonb_object_agg(plan, n), '{}'::jsonb) from
               (select a ->> 'plan' plan, count(*) n from owners where (a ->> 'subscribed')::boolean group by 1) x),
    'billingIssues', (select count(*) from public.subscriptions where billing_issue),
    'cancelling', (select count(*) from public.subscriptions where active and not will_renew and store <> 'admin'),
    'units', jsonb_build_object('total', (select count(*) from public.properties),
                                'connected', (select count(distinct property_id) from public.memberships where role = 'tenant')),
    'rent', jsonb_build_object(
       'month', (select coalesce(sum(amount), 0) from public.payments where kind = 'kira' and status in ('approved','partial') and month = to_char(now(), 'YYYY-MM')),
       'prevMonth', (select coalesce(sum(amount), 0) from public.payments where kind = 'kira' and status in ('approved','partial') and month = to_char(now() - interval '1 month', 'YYYY-MM'))),
    'supportOpen', (select count(*) from public.support_requests where status = 'open'),
    -- Aktivasyon hunisi: mülk sahibi → mülk ekledi → kiracı bağlandı → onaylı ödeme aldı.
    'funnel', (select jsonb_build_object(
       'owners', count(*),
       'withProperty', count(*) filter (where exists (select 1 from public.properties pr where pr.owner_id = o.id)),
       'withTenant', count(*) filter (where exists (select 1 from public.properties pr join public.memberships m on m.property_id = pr.id
                                                     where pr.owner_id = o.id and m.role = 'tenant')),
       'withPayment', count(*) filter (where exists (select 1 from public.properties pr join public.payments pa on pa.property_id = pr.id
                                                      where pr.owner_id = o.id and pa.status in ('approved','partial'))))
       from public.profiles o where o.role = 'landlord'),
    -- Etkin kullanıcı: son 7 / 30 günde en az bir işlem yapan (mülk sahibi, kiracı, ekip).
    'activeUsers', jsonb_build_object(
       'week', (select count(distinct actor) from public.activity where at > now() - interval '7 days'),
       'month', (select count(distinct actor) from public.activity where at > now() - interval '30 days')),
    -- Kiracı davetleri: dönemde oluşturulan ve kabul edilen.
    'invites', jsonb_build_object(
       'created', (select count(*) from public.invites where role = 'tenant' and created_at > now() - make_interval(0, 0, 0, d)),
       'accepted', (select count(*) from public.invites where role = 'tenant' and accepted_at > now() - make_interval(0, 0, 0, d))),
    -- Arıza / tadilat talepleri.
    'requests', jsonb_build_object(
       'open', (select count(*) from public.requests where status < 3),
       'done', (select count(*) from public.requests where status = 3),
       'period', (select count(*) from public.requests where req_date > current_date - d)),
    -- Geçen ayın ödemeleri: vadesinde (ödeme günü ≤ vade günü) ya da geç.
    'punctuality', (select jsonb_build_object(
       'onTime', count(*) filter (where pa.paid_on <= make_date(split_part(pa.month, '-', 1)::int, split_part(pa.month, '-', 2)::int, least(greatest(pr.due_day, 1), 28))),
       'late', count(*) filter (where pa.paid_on > make_date(split_part(pa.month, '-', 1)::int, split_part(pa.month, '-', 2)::int, least(greatest(pr.due_day, 1), 28))))
       from public.payments pa join public.properties pr on pr.id = pa.property_id
       where pa.kind = 'kira' and pa.status in ('approved','partial') and pa.paid_on is not null and pa.month = to_char(now() - interval '1 month', 'YYYY-MM')),
    'series', (select coalesce(jsonb_agg(jsonb_build_object('d', g::date,
                 'landlords', (select count(*) from public.profiles where role = 'landlord' and created_at::date = g::date),
                 'tenants', (select count(*) from public.profiles where role <> 'landlord' and created_at::date = g::date)) order by g), '[]'::jsonb)
               from generate_series(current_date - (d - 1), current_date, interval '1 day') g),
    -- Kurum kiraları (AVM, depo, GYO, site): tahsil edilen kira ve ciro farkı (tahakkukta TL'ye çevrilmiş tutar).
    'orgRent', jsonb_build_object(
       'month', (select public.admin_collected(array['kira','ciro'], to_char(now(), 'YYYY-MM'))),
       'prevMonth', (select public.admin_collected(array['kira','ciro'], to_char(now() - interval '1 month', 'YYYY-MM')))),
    -- Aidat hacmi: bireysel mülklerin onaylı aidat ödemeleri + sitelerde tahsil edilen aidat (yakıt, demirbaş, özel toplama dahil).
    'aidat', jsonb_build_object(
       'month', (select coalesce(sum(amount), 0) from public.payments where kind = 'aidat' and status in ('approved','partial') and month = to_char(now(), 'YYYY-MM')),
       'prevMonth', (select coalesce(sum(amount), 0) from public.payments where kind = 'aidat' and status in ('approved','partial') and month = to_char(now() - interval '1 month', 'YYYY-MM')),
       'siteMonth', (select public.admin_collected(array['aidat','yakit','demirbas','ozel'], to_char(now(), 'YYYY-MM'))),
       'sitePrev', (select public.admin_collected(array['aidat','yakit','demirbas','ozel'], to_char(now() - interval '1 month', 'YYYY-MM')))),
    -- Tahmini gelirin tabanı: ödeyen mülk sahipleri paket, dönem (aylık / yıllık) ve mülk adedine göre (fiyat uygulamada).
    'revenueBase', (select coalesce(jsonb_agg(x), '[]'::jsonb) from (
       -- Adet: yöneticinin verdiği pakette subscriptions.units, mağaza ürününde kimlikteki sayı ("bes_5_yillik"), yoksa 1.
       select o.a ->> 'plan' as plan, coalesce(sb.product_id, '') ~* '(yillik|yearly|annual)' as yearly, count(*) as owners,
              sum(greatest(coalesce(sb.units, (regexp_match(coalesce(sb.product_id, ''), '_([0-9]+)_(aylik|yillik)'))[1]::int, 1), 1)) as units
       from owners o left join public.subscriptions sb on sb.user_id = o.id
       where (o.a ->> 'subscribed')::boolean group by 1, 2) x),
    -- Kurumlar: sayı, sektör dağılımı, yönetilen birim (site dairesi, mağaza, depo) ve sözleşmedeki adet.
    'orgs', (select jsonb_build_object(
       'total', count(*), 'active', count(*) filter (where status = 'active'),
       'bySector', (select coalesce(jsonb_object_agg(sector, n), '{}'::jsonb) from (select sector, count(*) n from public.organizations group by 1) s),
       'units', (select count(*) from public.site_units),
       'contracted', coalesce(sum(units), 0),
       'ending', count(*) filter (where contract_until is not null and contract_until < current_date + 60)) from public.organizations)
  ) into res;
  return res;
end $$;
grant execute on function public.admin_kpis(int) to authenticated;

create table if not exists public.admin_costs (
  id           uuid primary key default gen_random_uuid(),
  title        text not null check (length(btrim(title)) between 1 and 120),
  category     text not null check (category in ('altyapi','magaza','odeme','vergi','pazarlama','hizmet','diger')),
  amount       numeric(14,2) not null check (amount > 0),
  currency     text not null default 'TRY' check (currency in ('TRY','USD','EUR')),
  vat_included boolean not null default true,
  vat_rate     numeric(5,2) not null default 20 check (vat_rate >= 0 and vat_rate <= 100),
  recurrence   text not null default 'once' check (recurrence in ('once','monthly','yearly')),
  start_on     date not null default current_date,
  end_on       date,
  note         text not null default '' check (length(note) <= 1000),
  created_by   uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  check (end_on is null or end_on >= start_on)
);
alter table public.admin_costs enable row level security;
drop policy if exists ac_admin on public.admin_costs;
create policy ac_admin on public.admin_costs for select to authenticated using (public.is_admin());
grant select on public.admin_costs to authenticated;
revoke insert, update, delete on public.admin_costs from anon, authenticated;

/** Yönetici: gider ekler ya da düzenler (p.id varsa). Kayıt İşlem kaydı'na düşer. */
create or replace function public.admin_cost_save(p jsonb)
returns uuid language plpgsql security definer set search_path = public as $$
declare cid uuid := nullif(p ->> 'id', '')::uuid; r public.admin_costs;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  r.title := btrim(coalesce(p ->> 'title', ''));
  r.category := coalesce(nullif(p ->> 'category', ''), 'diger');
  r.amount := nullif(p ->> 'amount', '')::numeric;
  r.currency := coalesce(nullif(p ->> 'currency', ''), 'TRY');
  r.vat_included := coalesce((p ->> 'vat_included')::boolean, true);
  r.vat_rate := coalesce(nullif(p ->> 'vat_rate', '')::numeric, 20);
  r.recurrence := coalesce(nullif(p ->> 'recurrence', ''), 'once');
  r.start_on := coalesce(nullif(p ->> 'start_on', '')::date, current_date);
  r.end_on := nullif(p ->> 'end_on', '')::date;
  r.note := coalesce(p ->> 'note', '');
  if r.title = '' then raise exception 'Başlık yaz.' using errcode = '22023'; end if;
  if r.amount is null or r.amount <= 0 then raise exception 'Tutar sıfırdan büyük olmalı.' using errcode = '22023'; end if;
  if r.end_on is not null and r.end_on < r.start_on then raise exception 'Bitiş, başlangıçtan önce olamaz.' using errcode = '22023'; end if;
  if cid is null then
    insert into public.admin_costs (title, category, amount, currency, vat_included, vat_rate, recurrence, start_on, end_on, note)
    values (r.title, r.category, r.amount, r.currency, r.vat_included, r.vat_rate, r.recurrence, r.start_on, r.end_on, r.note)
    returning id into cid;
    perform public.audit('cost.create', cid::text, jsonb_build_object('title', r.title, 'amount', r.amount, 'currency', r.currency, 'recurrence', r.recurrence));
  else
    update public.admin_costs set title = r.title, category = r.category, amount = r.amount, currency = r.currency, vat_included = r.vat_included,
      vat_rate = r.vat_rate, recurrence = r.recurrence, start_on = r.start_on, end_on = r.end_on, note = r.note, updated_at = now()
    where id = cid;
    if not found then raise exception 'Gider bulunamadı' using errcode = 'P0002'; end if;
    perform public.audit('cost.update', cid::text, jsonb_build_object('title', r.title, 'amount', r.amount, 'currency', r.currency, 'recurrence', r.recurrence));
  end if;
  return cid;
end $$;
grant execute on function public.admin_cost_save(jsonb) to authenticated;

create or replace function public.admin_cost_delete(cid uuid)
returns void language plpgsql security definer set search_path = public as $$
declare ttl text;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  delete from public.admin_costs where id = cid returning title into ttl;
  if ttl is null then raise exception 'Gider bulunamadı' using errcode = 'P0002'; end if;
  perform public.audit('cost.delete', cid::text, jsonb_build_object('title', ttl));
end $$;
grant execute on function public.admin_cost_delete(uuid) to authenticated;

-- ===== migration: 20261107105313_depozito_otomatik_kira.sql =====
-- Depozito ve ticari portföyde otomatik kira.
-- 1. Birim sözleşmesinde depozito (AVM, depo, GYO): tutar ve para birimi, tür (nakit, teminat mektubu, banka blokesi),
--    alındığı gün; teminat mektubunda banka ve bitiş; sözleşme bitince iade günü, iade edilen tutar ve kesinti nedeni.
--    Kiracı kendi depozitosunu görür (my_site_units → deposit). Teminat mektubunun bitişine 30 ve 7 gün kala birim yetkisi olan
--    yöneticiye bildirim (her gün çalışan site_reminders içinden; ayrı zamanlama yok).
-- 2. Otomatik tahakkuk (site_auto) AVM, depo ve GYO'yu da kapsar: kiracısı olan ve sözleşmesi süren birime ayın kirası ve ortak
--    gideri yazılır. Kural elle oluşturmayla aynı: KDV'li sözleşmede %20 eklenir, stopajlıda %20 düşülür, vade sözleşmedeki ödeme
--    günü; dövizli kira o günün TCMB satış kuruyla (fx_rate) TL'ye çevrilir, asıl tutar ve kur saklanır. Kur yoksa o birim
--    yazılmaz ve iş ertesi gün yeniden dener. Aynı ay elle oluşturulmuş kayıt varsa ikincisi yazılmaz. Ticari kurumda varsayılan kapalı.
-- Yeni sütunlar boş başlar; işlev gövdeleri eski alanları korur. Eski kodla uyumlu, yeniden çalıştırılabilir.

alter table public.site_units add column if not exists deposit_amount     numeric check (deposit_amount is null or deposit_amount >= 0);
alter table public.site_units add column if not exists deposit_currency   text not null default 'TRY';
alter table public.site_units add column if not exists deposit_kind       text not null default 'nakit';
alter table public.site_units add column if not exists deposit_on         date;
alter table public.site_units add column if not exists deposit_bank       text not null default '' check (length(deposit_bank) <= 120);
alter table public.site_units add column if not exists deposit_until      date;
alter table public.site_units add column if not exists deposit_returned_on date;
alter table public.site_units add column if not exists deposit_returned   numeric check (deposit_returned is null or deposit_returned >= 0);
alter table public.site_units add column if not exists deposit_cut_reason text not null default '' check (length(deposit_cut_reason) <= 300);
alter table public.site_units drop constraint if exists site_units_deposit_currency_check;
alter table public.site_units add constraint site_units_deposit_currency_check check (deposit_currency in ('TRY','USD','EUR'));
alter table public.site_units drop constraint if exists site_units_deposit_kind_check;
alter table public.site_units add constraint site_units_deposit_kind_check check (deposit_kind in ('nakit','teminat','bloke'));

create or replace function public.my_site_units()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'unit_id', u.id, 'org_id', o.id, 'org', o.name, 'sector', o.sector, 'block', u.block, 'no', u.no, 'area', u.area, 'aidat', u.aidat,
    'payer', u.payer, 'role', l.role, 'rent', u.rent,
    'payer_effective', public.site_payer(u.id), 'pays', public.site_payer(u.id) = l.role, 'currency', u.currency, 'turnover_rate', u.turnover_rate,
    'lease_start', u.lease_start, 'lease_end', u.lease_end,
    'deposit', case when u.deposit_amount is null then null else jsonb_build_object('amount', u.deposit_amount, 'currency', u.deposit_currency,
      'kind', u.deposit_kind, 'on', u.deposit_on, 'bank', u.deposit_bank, 'until', u.deposit_until,
      'returned_on', u.deposit_returned_on, 'returned', u.deposit_returned, 'cut_reason', u.deposit_cut_reason) end,
    'property_id', (select p.id from public.properties p where p.site_unit_id = u.id
                     and (p.owner_id = auth.uid() or exists (select 1 from public.memberships m where m.property_id = p.id and m.user_id = auth.uid()))
                     limit 1)) order by o.name, u.block, u.no), '[]'::jsonb)
  from (select unit_id, case when bool_or(role = 'malik') then 'malik' else 'kiraci' end as role
          from public.site_links(auth.uid()) group by unit_id) l
  join public.site_units u on u.id = l.unit_id join public.organizations o on o.id = u.org_id
$$;
grant execute on function public.my_site_units() to authenticated;

/** Teminat mektubu bitişine 30 ve 7 gün kala: birim yetkisi olan yöneticilere bildirim (iade edilmemiş, etkin kurum). */
create or replace function public.site_deposit_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  insert into public.notifications (user_id, title, body, url, tag)
  select p.u, public.unit_label(u.id) || ': teminat mektubu ' || (u.deposit_until - today) || ' gün sonra bitiyor',
         coalesce(nullif(u.deposit_bank, '') || ' · ', '') || 'Bitiş ' || to_char(u.deposit_until, 'DD.MM.YYYY') || '. Yenilenmesini ya da yerine depozito alınmasını iste.',
         '/uygulama/site/birimler', 'deposit-' || u.id || '-' || (u.deposit_until - today)
  from public.site_units u join public.organizations o on o.id = u.org_id and o.status = 'active'
  cross join lateral public.org_people(u.org_id, 'units.manage') p(u)
  where u.deposit_kind = 'teminat' and u.deposit_until is not null and u.deposit_returned_on is null
    and (u.deposit_until - today) in (30, 7)
  on conflict do nothing;
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_deposit_reminders(date) from public, anon, authenticated;

create or replace function public.site_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  with due as (
    select c.*, coalesce(c.due_on, (date_trunc('month', to_date(c.month, 'YYYY-MM')) + interval '1 month' - interval '1 day')::date) as last_day,
           u.payer, public.unit_label(c.unit_id) as lbl
    from public.site_charges c join public.site_units u on u.id = c.unit_id
    join public.organizations o on o.id = c.org_id and o.status = 'active'
    where c.status in ('open','partial','rejected')
  ), stage as (
    select d.*, case today - d.last_day when -3 then 'soon' when 0 then 'due' when 5 then 'late' when 15 then 'late2' end as st
    from due d
  ), cand as (
    -- Dairenin hesabı bağlı kişileri: doğrudan kayıtlı malik/kiracı ve bağlı mülkün kiracısı.
    select s.*, x.user_id, x.role from stage s
    join lateral (
      select r.user_id, r.role from public.site_residents r where r.unit_id = s.unit_id and r.user_id is not null
      union
      select m.user_id, 'kiraci' from public.properties p join public.memberships m on m.property_id = p.id and m.role = 'tenant'
       where p.site_unit_id = s.unit_id
    ) x on true
    where s.st is not null
  ), who as (
    -- Ödeyen: dairede seçilen rol (aidatı kim öder); o rolde kimse yoksa diğer rol.
    select c.* from cand c where c.role = public.site_payer(c.unit_id)
  )
  insert into public.notifications (user_id, title, body, url, tag)
  select distinct on (w.user_id, w.id) w.user_id,
         w.lbl || case when w.kind = 'kira' then ': kira ' else ': aidat ' end || case when w.st in ('late','late2') then 'gecikti' else 'günü yaklaşıyor' end,
         to_char(to_date(w.month, 'YYYY-MM'), 'MM.YYYY') || ' ' || public.charge_word(w.kind, w.title)
           || ' ' || public.fmt_tl(w.amount - case when w.status = 'partial' then w.paid_amount else 0 end)
           || case when w.st in ('late','late2') then ', son gün ' || to_char(w.last_day, 'DD.MM.YYYY') || ' idi.' else ', son gün ' || to_char(w.last_day, 'DD.MM.YYYY') || '.' end,
         '/uygulama/sitem', 'aidat-' || w.st || '-' || w.id
  from who w left join public.profiles pr on pr.id = w.user_id
  where coalesce((pr.settings ->> 'remindAidat')::boolean, true)
  on conflict do nothing;
  perform public.site_deposit_reminders(today);
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_reminders(date) from public, anon, authenticated;

/** Otomatik tahakkuk: sitede o ayın aidatı (aidatı tanımlı her daire); AVM, depo ve GYO'da kiracısı olan ve sözleşmesi süren
    birimlerin kirası ve ortak gideri. Aynı ay için ikinci çalıştırma bir şey eklemez. */
create or replace function public.site_auto_run(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare a record; m text := to_char(today, 'YYYY-MM'); m0 date := date_trunc('month', today)::date;
        m1 date := (date_trunc('month', today) + interval '1 month' - interval '1 day')::date; n int := 0; k int; missing boolean;
begin
  for a in select s.*, o.sector, o.modules from public.site_auto s join public.organizations o on o.id = s.org_id and o.status = 'active'
           where s.enabled and o.sector in ('site','avm','depo','gyo') and extract(day from today) >= s.run_day
             and coalesce(s.last_month, '') < m and m >= coalesce(s.start_month, m) loop
    missing := false;
    if a.sector = 'site' then
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on)
      select a.org_id, u.id, m, 'aidat', '', u.aidat,
             (m0 + (a.due_day - 1) + case when a.due_day < a.run_day then interval '1 month' else interval '0' end)::date
      from public.site_units u where u.org_id = a.org_id and u.aidat > 0
      on conflict (unit_id, month, kind, title) do nothing;
      get diagnostics k = row_count;
      n := n + k;
    else
      -- Kiracısı olan ve sözleşmesi bu ay süren birimler.
      create temporary table if not exists _auto_units (id uuid, rent numeric, currency text, rate numeric, mult numeric, aidat numeric, due date) on commit drop;
      truncate _auto_units;
      insert into _auto_units
      select u.id, u.rent, u.currency, public.fx_rate(u.currency, today),
             case when u.vat then 1.2 when u.stopaj then 0.8 else 1 end, u.aidat,
             case when u.due_day is not null then m0 + (u.due_day - 1) else null end
      from public.site_units u
      where u.org_id = a.org_id
        and (u.lease_start is null or u.lease_start <= m1) and (u.lease_end is null or u.lease_end >= m0)
        and (exists (select 1 from public.site_residents r where r.unit_id = u.id and r.role = 'kiraci')
             or exists (select 1 from public.properties p join public.memberships mb on mb.property_id = p.id and mb.role = 'tenant' where p.site_unit_id = u.id));
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, currency, fx, orig_amount, due_on)
      select a.org_id, x.id, m, 'kira', '', round(x.rent * x.rate * x.mult, 2), x.currency,
             case when x.currency <> 'TRY' then x.rate end, case when x.currency <> 'TRY' then x.rent end, x.due
      from _auto_units x where x.rent > 0 and x.rate is not null
      on conflict (unit_id, month, kind, title) do nothing;
      get diagnostics k = row_count;
      n := n + k;
      if 'ortak_gider' = any(a.modules) then
        insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on)
        select a.org_id, x.id, m, 'ortak_gider', '', x.aidat, x.due from _auto_units x where x.aidat > 0
        on conflict (unit_id, month, kind, title) do nothing;
        get diagnostics k = row_count;
        n := n + k;
      end if;
      missing := exists (select 1 from _auto_units x where x.rent > 0 and x.rate is null);
    end if;
    -- Kuru henüz olmayan dövizli birim varsa ay kapanmaz; iş ertesi gün yalnız eksikleri yazar.
    if not missing then update public.site_auto set last_month = m where org_id = a.org_id; end if;
  end loop;
  return n;
end $$;
revoke execute on function public.site_auto_run(date) from public, anon, authenticated;

-- ===== migration: 20261107110146_site_kasa.sql =====
-- Site kasası ve gider eki.
-- 1. Gidere fatura ya da fiş eki: dosya sitenin klasöründe (site-<kurum>/…); yol başka kurumun klasörünü gösteremez.
-- 2. Kasa (aidat havuzu): açılış bakiyesi ve günü (sitenin anahtar'a geçtiği gün). Kasa hesabı uygulamada yapılır:
--    devreden + dönemde tahsil edilen aidat − dönemin giderleri = kasada kalan. Açılış girilmezse kasa sıfırdan başlar.
--    Okuma: kurum üyesi; yazma: tahakkuk ya da gider yetkisi olan.
-- Kategoriler mevcut "cat" alanında kalır (eski serbest metinler bozulmaz, işletme projesiyle eşleşme sürer).
-- Yeni sütunlar ve tablo; eski kodla uyumlu, yeniden çalıştırılabilir.

alter table public.site_expenses add column if not exists receipt_path text;
alter table public.site_expenses add column if not exists receipt_name text not null default '';
alter table public.site_expenses drop constraint if exists site_expenses_receipt_check;
alter table public.site_expenses add constraint site_expenses_receipt_check
  check ((receipt_path is null or position('site-' || org_id::text || '/' in receipt_path) = 1) and length(receipt_name) <= 200);

create table if not exists public.site_cash (
  org_id     uuid primary key references public.organizations(id) on delete cascade,
  opening    numeric not null default 0,
  opening_on date not null default current_date,
  updated_by uuid references public.profiles(id) on delete set null default auth.uid(),
  updated_at timestamptz not null default now()
);
alter table public.site_cash enable row level security;
drop policy if exists not_banned on public.site_cash;
create policy not_banned on public.site_cash as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());
drop policy if exists scash_read on public.site_cash;
create policy scash_read on public.site_cash for select to authenticated using (public.is_org_member(org_id) or public.is_admin());
drop policy if exists scash_write on public.site_cash;
create policy scash_write on public.site_cash for all to authenticated
  using (public.org_can(org_id, 'charges.manage') or public.org_can(org_id, 'expenses.manage'))
  with check (public.org_can(org_id, 'charges.manage') or public.org_can(org_id, 'expenses.manage'));
grant select, insert, update, delete on public.site_cash to authenticated;

-- ===== migration: 20261107111245_duzenli_gider_seffaflik.sql =====
-- Düzenli giderler ve sakinlere kasa özeti (site).
-- 1. Düzenli gider (ör. personel maaşı): kategori, tutar, ayın günü, başlangıç ve isteğe bağlı bitiş ayı. Her gün çalışan iş
--    (site_recurring_run, 09:15 İstanbul) günü gelen ayın giderini kayda düşer; aynı ay iki kez yazılmaz (recurring_id + gün).
-- 2. Şeffaflık (yönetim açarsa; varsayılan kapalı): sakin aylık kasa özetini (devreden, tahsilat, gider, kalan) ve kategori
--    toplamlarını görür (site_cash_summary). Faturaları göstermek ayrı bir seçenektir.
-- Yeni tablo, sütunlar ve işlevler; eski kodla uyumlu, yeniden çalıştırılabilir.

alter table public.site_cash add column if not exists share_summary  boolean not null default false;
alter table public.site_cash add column if not exists share_receipts boolean not null default false;

create table if not exists public.site_recurring_expenses (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null references public.organizations(id) on delete cascade,
  cat         text not null check (length(cat) between 1 and 60),
  amount      numeric not null check (amount > 0),
  day         int not null default 1 check (day between 1 and 28),
  note        text not null default '' check (length(note) <= 500),
  start_month text not null check (start_month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  end_month   text check (end_month is null or end_month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  active      boolean not null default true,
  last_month  text,
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now(),
  check (end_month is null or end_month >= start_month)
);
create index if not exists site_recurring_org on public.site_recurring_expenses (org_id);
alter table public.site_recurring_expenses enable row level security;
drop policy if exists not_banned on public.site_recurring_expenses;
create policy not_banned on public.site_recurring_expenses as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());
drop policy if exists sre_read on public.site_recurring_expenses;
create policy sre_read on public.site_recurring_expenses for select to authenticated
  using (public.org_can(org_id, 'expenses.manage') or public.org_can(org_id, 'reports.view') or public.is_admin());
drop policy if exists sre_write on public.site_recurring_expenses;
create policy sre_write on public.site_recurring_expenses for all to authenticated
  using (public.org_can(org_id, 'expenses.manage')) with check (public.org_can(org_id, 'expenses.manage'));
grant select, insert, update, delete on public.site_recurring_expenses to authenticated;

alter table public.site_expenses add column if not exists recurring_id uuid references public.site_recurring_expenses(id) on delete set null;
create unique index if not exists site_expenses_recurring on public.site_expenses (recurring_id, spent_on) where recurring_id is not null;

/** Düzenli giderleri kayda düşer: günü gelen (ya da kaçırılan) ayın gideri; aynı ay ikinci kez yazılmaz. */
create or replace function public.site_recurring_run(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare m text := to_char(today, 'YYYY-MM'); m0 date := date_trunc('month', today)::date; n int;
begin
  insert into public.site_expenses (org_id, cat, amount, spent_on, note, recurring_id)
  select r.org_id, r.cat, r.amount, m0 + (r.day - 1), r.note, r.id
  from public.site_recurring_expenses r join public.organizations o on o.id = r.org_id and o.status = 'active'
  where r.active and r.start_month <= m and (r.end_month is null or r.end_month >= m)
    and extract(day from today) >= r.day and coalesce(r.last_month, '') < m
  on conflict do nothing;
  get diagnostics n = row_count;
  update public.site_recurring_expenses r set last_month = m
  from public.organizations o
  where o.id = r.org_id and o.status = 'active' and r.active and r.start_month <= m and (r.end_month is null or r.end_month >= m)
    and extract(day from today) >= r.day and coalesce(r.last_month, '') < m;
  return n;
end $$;
revoke execute on function public.site_recurring_run(date) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-site-recurring';
    perform cron.schedule('anahtar-site-recurring', '15 6 * * *', 'select public.site_recurring_run()');
  end if;
end $$;

/** Ayın kasa özeti (m: YYYY-AA): yönetimde Raporlar ya da Giderler yetkisi olan her zaman; sakin yalnız yönetim açtıysa.
    { carry, income, spent, left, byCat: [{cat, total}], receipts?: [...] } (receipts yalnız fatura paylaşımı açıksa). */
create or replace function public.site_cash_summary(oid uuid, m text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  c public.site_cash;
  d0 date := to_date(m, 'YYYY-MM');
  d1 date := (to_date(m, 'YYYY-MM') + interval '1 month')::date;
  start date;
  carry numeric; income numeric; spent numeric;
  staff boolean := public.org_can(oid, 'reports.view') or public.org_can(oid, 'expenses.manage') or public.is_admin();
begin
  if m !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'Ay geçersiz' using errcode = '22023'; end if;
  select * into c from public.site_cash where org_id = oid;
  if not staff and not (public.is_site_resident(oid) and coalesce(c.share_summary, false)) then
    raise exception 'Kasa özeti paylaşılmıyor' using errcode = '42501';
  end if;
  start := coalesce(c.opening_on, '0001-01-01'::date);
  with col as (
    select coalesce(x.paid_on, (to_date(x.month, 'YYYY-MM') + interval '1 month' - interval '1 day')::date) as day,
           case when x.status = 'paid' then x.amount else x.paid_amount end as v
    from public.site_charges x where x.org_id = oid and x.kind in ('aidat','yakit','demirbas','ozel') and x.status in ('paid','partial')
  ), ex as (select spent_on as day, amount as v from public.site_expenses where org_id = oid)
  select coalesce(c.opening, 0)
           + coalesce((select sum(v) from col where day >= start and day < d0), 0)
           - coalesce((select sum(v) from ex where day >= start and day < d0), 0),
         coalesce((select sum(v) from col where day >= start and day >= d0 and day < d1), 0),
         coalesce((select sum(v) from ex where day >= start and day >= d0 and day < d1), 0)
    into carry, income, spent;
  return jsonb_build_object('month', m, 'carry', carry, 'income', income, 'spent', spent, 'left', carry + income - spent,
    'byCat', (select coalesce(jsonb_agg(jsonb_build_object('cat', cat, 'total', t) order by t desc), '[]'::jsonb) from (
       select cat, sum(amount) t from public.site_expenses where org_id = oid and spent_on >= greatest(d0, start) and spent_on < d1 group by cat) s),
    'receipts', case when staff or coalesce(c.share_receipts, false) then (select coalesce(jsonb_agg(jsonb_build_object('cat', cat, 'amount', amount,
       'day', spent_on, 'name', receipt_name, 'path', receipt_path) order by spent_on), '[]'::jsonb)
       from public.site_expenses where org_id = oid and receipt_path is not null and spent_on >= greatest(d0, start) and spent_on < d1) else null end);
end $$;
grant execute on function public.site_cash_summary(uuid, text) to authenticated;

-- ===== migration: 20261107114856_tutanak_kilidi.sql =====
-- Giriş tutanağı: iki taraf onaylayınca sistem tarafında kilitlenir.
--   * İki onaydan sonra property_shared.inspect (odalar, fotoğraflar, açıklamalar, onaylar) hiçbir kullanıcı tarafından değiştirilemez.
--   * Onay zamanı ve onaylayanın adı sunucuda yazılır (istemci gönderse de ezilir): tenantAt/tenantBy, landlordAt/landlordBy.
--   * İkisi de onaylayınca lockedAt (kilit zamanı) ve hash (içeriğin SHA-256 özeti) yazılır; onay geri alınırsa (kilit öncesi) silinir.
--   * Kilitli tutanaktaki fotoğraf dosyaları depodan silinemez.
-- Eski kodla uyumludur: yalnızca işlev ve politika günceller; eski onaylı (zaman damgasız) tutanaklar da kilitlenir.
-- Yeniden çalıştırılabilir.

/** İki taraf da onaylamış mı (kilitli tutanak). */
create or replace function public.inspect_locked(j jsonb)
returns boolean language sql immutable set search_path = public as $$
  select coalesce((j ->> 'tenantOk')::boolean, false) and coalesce((j ->> 'landlordOk')::boolean, false)
$$;

/** Depo yolu, kilitli bir giriş tutanağının fotoğrafıysa true (dosya silinemez). Yol: <ev kimliği>/<dosya>. */
create or replace function public.file_in_locked_inspect(fname text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.property_shared s
                  where s.property_id = split_part(fname, '/', 1)
                    and public.inspect_locked(s.inspect)
                    and position(fname in s.inspect::text) > 0)
$$;

drop policy if exists evim_delete on storage.objects;
create policy evim_delete on storage.objects for delete to authenticated
  using (bucket_id = 'evim' and public.is_owner((storage.foldername(name))[1]) and not public.file_in_locked_inspect(name));

-- Ortak alan koruması (önceki sürüm: baseline) + tutanak kilidi, onay zamanı ve özeti.
create or replace function public.guard_shared()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  r text := case when public.member_role(new.property_id) = 'tenant' then 'tenant' else 'landlord' end;
  other_flag text;
  ins jsonb;
  side text;
  nm text;
begin
  if auth.uid() is null then new.updated_at := now(); return new; end if;
  if not public.member_can(new.property_id, 'shared') then
    raise exception 'Bu rol tutanak ve çıkış kaydını değiştiremez' using errcode = '42501';
  end if;
  if public.inspect_locked(old.inspect) and new.inspect is distinct from old.inspect then
    raise exception 'Giriş tutanağı iki tarafın onayıyla kilitlendi; değiştirilemez' using errcode = '42501';
  end if;
  other_flag := case when r = 'tenant' then 'landlordOk' else 'tenantOk' end;
  if coalesce((new.inspect ->> other_flag)::boolean, false)
     and not coalesce((old.inspect ->> other_flag)::boolean, false) then
    raise exception 'Karşı tarafın tutanak onayı verilemez' using errcode = '42501';
  end if;
  if new.move_out is not null then
    if coalesce((new.move_out ->> other_flag)::boolean, false)
       and not coalesce((old.move_out ->> other_flag)::boolean, false) then
      raise exception 'Karşı tarafın çıkış onayı verilemez' using errcode = '42501';
    end if;
    if r = 'tenant' and ((new.move_out -> 'deductions') is distinct from (old.move_out -> 'deductions')
                         or (new.move_out -> 'refunded') is distinct from (old.move_out -> 'refunded')) then
      raise exception 'Kesinti ve iadeyi yalnızca mülk sahibi girebilir' using errcode = '42501';
    end if;
  end if;
  if r = 'tenant' and old.move_out is not null and new.move_out is null then
    raise exception 'Çıkış sürecini yalnızca mülk sahibi iptal edebilir' using errcode = '42501';
  end if;
  if r = 'tenant' and new.renewal is distinct from old.renewal then
    if old.renewal is null or (old.renewal ->> 'status') <> 'sent' or (new.renewal ->> 'status') <> 'accepted'
       or (new.renewal - 'status') is distinct from (old.renewal - 'status') then
      raise exception 'Kiracı yenileme teklifini yalnızca kabul edebilir' using errcode = '42501';
    end if;
  end if;

  -- Onay zamanı ve adı: yalnızca kendi tarafının onayı yeni verildiğinde şimdi yazılır; eski onayların değeri korunur, geri alınanlar silinir.
  if not public.inspect_locked(old.inspect) then
    ins := coalesce(new.inspect, '{}'::jsonb);
    select coalesce(m.display_name, '') into nm from public.memberships m where m.property_id = new.property_id and m.user_id = auth.uid();
    foreach side in array array['tenant', 'landlord'] loop
      ins := ins - (side || 'At') - (side || 'By');
      if coalesce((ins ->> (side || 'Ok'))::boolean, false) then
        if coalesce((old.inspect ->> (side || 'Ok'))::boolean, false) then
          ins := ins || jsonb_strip_nulls(jsonb_build_object(side || 'At', old.inspect -> (side || 'At'), side || 'By', old.inspect -> (side || 'By')));
        elsif side = r then
          ins := ins || jsonb_build_object(side || 'At', to_jsonb(now()), side || 'By', coalesce(nm, ''));
        end if;
      end if;
    end loop;
    ins := ins - 'lockedAt' - 'hash';
    if public.inspect_locked(ins) then
      ins := ins || jsonb_build_object('lockedAt', to_jsonb(now()),
        'hash', encode(sha256(convert_to((ins - 'tenantAt' - 'tenantBy' - 'landlordAt' - 'landlordBy')::text, 'UTF8')), 'hex'));
    end if;
    new.inspect := ins;
  end if;
  new.updated_at := now();
  return new;
end $$;

-- ===== migration: 20261107201028_site_tahakkuk_koruma.sql =====
-- Site tahakkuk koruması ve bildirimi
-- 1) Tutarı sıfır ya da eksi olan tahakkuk yazılamaz (boş tutarla "Ek ödeme iste" 30 daireye ₺0'lık, hiç ödenemeyecek kayıt
--    açıyordu). Otomatik aidat ve kira işleri zaten yalnız sıfırdan büyük tutar yazar; eski kayıtlar etkilenmez (yalnız INSERT).
-- 2) Yönetim elle tahakkuk yazınca (ek ödeme, elle aidat) dairenin sakinlerine bildirim gider; formdaki "sakinler bildirim alır"
--    sözü bugüne kadar karşılanmıyordu. Otomatik aidat (oturumsuz zamanlanmış iş) bildirim üretmez; onun hatırlatmaları ayrıdır.
-- Yeni işlev ve tetikleyiciler; eski kodla uyumlu, yeniden çalıştırılabilir.

/** "2026-11" → "Kasım 2026" (bildirim metinleri için). */
create or replace function public.month_tr(m text)
returns text language sql immutable as $$
  select case when m ~ '^\d{4}-(0[1-9]|1[0-2])$'
    then (array['Ocak','Şubat','Mart','Nisan','Mayıs','Haziran','Temmuz','Ağustos','Eylül','Ekim','Kasım','Aralık'])[substr(m, 6, 2)::int]
         || ' ' || substr(m, 1, 4)
    else coalesce(m, '') end
$$;
revoke execute on function public.month_tr(text) from public, anon, authenticated;

/** Dairenin hesabı bağlı sakinleri: malik ve kiracı kayıtları ile daireye bağlı mülkün kiracısı (bildirim alıcıları). */
create or replace function public.site_unit_people(unit uuid)
returns setof uuid language sql stable security definer set search_path = public as $$
  select r.user_id from public.site_residents r where r.unit_id = unit and r.user_id is not null
  union
  select m.user_id from public.properties p join public.memberships m on m.property_id = p.id and m.role = 'tenant'
   where p.site_unit_id = unit
$$;
revoke execute on function public.site_unit_people(uuid) from public, anon, authenticated;

/** Yeni tahakkukta tutar sıfırdan büyük olmalı. */
create or replace function public.guard_site_charge_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.amount is null or new.amount <= 0 then
    raise exception 'Tutar sıfırdan büyük olmalı' using errcode = '22023';
  end if;
  return new;
end $$;
revoke execute on function public.guard_site_charge_insert() from public, anon, authenticated;
drop trigger if exists guard_site_charge_insert on public.site_charges;
create trigger guard_site_charge_insert before insert on public.site_charges for each row execute function public.guard_site_charge_insert();

/** Yönetimin elle yazdığı tahakkuk: dairenin sakinlerine "yeni ödeme" bildirimi (yazan kişi hariç). */
create or replace function public.on_site_charge_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return null; end if;   -- zamanlanmış otomatik aidat ve kira
  insert into public.notifications (user_id, title, body, url)
  select u, 'Yeni ödeme: ' || public.unit_label(new.unit_id),
         public.month_tr(new.month) || ' ' || public.charge_word(new.kind, new.title) || ': ' || public.fmt_tl(new.amount),
         '/uygulama/odemeler'
  from public.site_unit_people(new.unit_id) u
  where u is distinct from auth.uid();
  return null;
end $$;
revoke execute on function public.on_site_charge_insert() from public, anon, authenticated;
drop trigger if exists on_site_charge_insert on public.site_charges;
create trigger on_site_charge_insert after insert on public.site_charges for each row execute function public.on_site_charge_insert();

-- ===== migration: 20261107201029_site_projeleri.sql =====
-- Site projeleri: çatı onarımı, dış cephe boyası, otopark gibi işler; aşama aşama ilerler ve sakinler her aşamada bilgilenir.
-- Aşamalar: Proje açıldı (acildi) → Teklif alındı (teklif) → Yapıma başlandı (yapim) → Tamamlandı (tamam); yan durum: Askıda.
-- Yönetim projeyi açar (bütçe, harcanan, tarihler, kapak fotoğrafı) → sakinlere "yeni site projesi" bildirimi gider.
-- Aşama yalnız bir güncelleme kaydıyla ilerler (not, en çok 12 fotoğraf, isteğe bağlı ilerleme yüzdesi); her aşama
-- değişikliğinde sakinlere aşamanın adıyla bildirim gider ("Dış cephe boyası: Teklif alındı"). Projeyi düzenlemek aşamayı
-- değiştirmez; böylece her aşamanın tarihli, fotoğraflı kaydı kalır.
-- Sitenin bütün sakinleri (malik, kiracı ve daireye bağlı mülkün kiracısı) projeleri ve güncellemeleri görür.
-- Yazma yetkisi yeni "projects.manage" (Site projeleri) yetkisindedir: master her zaman, diğer yöneticiler rolüyle.
-- Fotoğraflar sitenin dosya klasöründedir (site-<kurum>/…; erişim site_folder_ok ile).
-- Yeni tablolar ve işlevler; org_perm_list'e yalnız yetki eklenir. Eski kodla uyumlu, yeniden çalıştırılabilir.

/** Yetki kataloğu (domain/org.js → PERMS): "projects.manage" eklendi. */
create or replace function public.org_perm_list()
returns text[] language sql immutable as $$
  select array['org.settings','org.members','units.manage','residents.manage','charges.manage','payments.approve',
               'expenses.manage','requests.manage','announce','documents.manage','reports.view','projects.manage']
$$;

create table if not exists public.site_projects (
  id         uuid primary key default gen_random_uuid(),
  org_id     uuid not null references public.organizations(id) on delete cascade,
  title      text not null check (length(btrim(title)) between 2 and 160),
  body       text not null default '' check (length(body) <= 4000),
  status     text not null default 'acildi' check (status in ('acildi','teklif','yapim','askida','tamam')),
  progress   int not null default 0 check (progress between 0 and 100),
  budget     numeric check (budget is null or budget >= 0),
  spent      numeric check (spent is null or spent >= 0),
  start_on   date,
  end_on     date,
  cover      text check (cover is null or cover ~ '^site-[0-9a-f-]{36}/'),
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (start_on is null or end_on is null or end_on >= start_on),
  check (cover is null or position('site-' || org_id::text || '/' in cover) = 1)
);
create index if not exists site_projects_org on public.site_projects (org_id, created_at desc);

create table if not exists public.site_project_updates (
  id         uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.site_projects(id) on delete cascade,
  org_id     uuid not null references public.organizations(id) on delete cascade,
  body       text not null default '' check (length(body) <= 4000),
  status     text check (status is null or status in ('acildi','teklif','yapim','askida','tamam')),
  progress   int check (progress is null or progress between 0 and 100),
  photos     text[] not null default '{}' check (cardinality(photos) <= 12),
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  check (length(btrim(body)) > 0 or cardinality(photos) > 0 or status is not null or progress is not null)
);
create index if not exists site_project_updates_project on public.site_project_updates (project_id, created_at desc);

alter table public.site_projects enable row level security;
alter table public.site_project_updates enable row level security;
drop policy if exists not_banned on public.site_projects;
create policy not_banned on public.site_projects as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());
drop policy if exists not_banned on public.site_project_updates;
create policy not_banned on public.site_project_updates as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());

-- Okuma: kurum yönetimi ve sitenin sakinleri. Yazma: Site projeleri yetkisi.
drop policy if exists spj_read on public.site_projects;
create policy spj_read on public.site_projects for select to authenticated
  using (public.is_org_member(org_id) or public.site_linked(org_id) or public.is_admin());
drop policy if exists spj_write on public.site_projects;
create policy spj_write on public.site_projects for all to authenticated
  using (public.org_can(org_id, 'projects.manage')) with check (public.org_can(org_id, 'projects.manage'));

drop policy if exists spu_read on public.site_project_updates;
create policy spu_read on public.site_project_updates for select to authenticated
  using (public.is_org_member(org_id) or public.site_linked(org_id) or public.is_admin());
drop policy if exists spu_insert on public.site_project_updates;
create policy spu_insert on public.site_project_updates for insert to authenticated
  with check (public.org_can(org_id, 'projects.manage') and created_by = auth.uid()
    and exists (select 1 from public.site_projects p where p.id = project_id and p.org_id = site_project_updates.org_id)
    and not exists (select 1 from unnest(photos) x where position('site-' || org_id::text || '/' in x) <> 1));
drop policy if exists spu_delete on public.site_project_updates;
create policy spu_delete on public.site_project_updates for delete to authenticated
  using (public.org_can(org_id, 'projects.manage'));

/** Aşamanın bildirimdeki adı. */
create or replace function public.project_stage_tr(s text)
returns text language sql immutable as $$
  select case s when 'acildi' then 'Proje açıldı' when 'teklif' then 'Teklif alındı' when 'yapim' then 'Yapıma başlandı'
                when 'askida' then 'Askıya alındı' when 'tamam' then 'Tamamlandı' else coalesce(s, '') end
$$;
revoke execute on function public.project_stage_tr(text) from public, anon, authenticated;

/** Proje koruması: kurum, oluşturan ve oluşturma zamanı değişmez; aşama yalnız güncelleme kaydıyla (tetikleyiciden) değişir. */
create or replace function public.guard_site_project()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.org_id <> old.org_id then raise exception 'Proje başka siteye taşınamaz' using errcode = '42501'; end if;
  new.created_by := old.created_by;
  new.created_at := old.created_at;
  if pg_trigger_depth() <= 1 then new.status := old.status; end if;   -- doğrudan düzenleme aşamayı değiştirmez
  new.updated_at := now();
  return new;
end $$;
revoke execute on function public.guard_site_project() from public, anon, authenticated;
drop trigger if exists guard_site_project on public.site_projects;
create trigger guard_site_project before update on public.site_projects for each row execute function public.guard_site_project();

/** Yeni proje her zaman "Proje açıldı" aşamasında başlar. */
create or replace function public.guard_site_project_insert()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.status := 'acildi';
  return new;
end $$;
revoke execute on function public.guard_site_project_insert() from public, anon, authenticated;
drop trigger if exists guard_site_project_insert on public.site_projects;
create trigger guard_site_project_insert before insert on public.site_projects for each row execute function public.guard_site_project_insert();

/** Sitenin hesabı bağlı bütün sakinleri: malik ve kiracı kayıtları ile daireye bağlı mülklerin kiracıları. */
create or replace function public.site_org_people(oid uuid)
returns setof uuid language sql stable security definer set search_path = public as $$
  select r.user_id from public.site_residents r where r.org_id = oid and r.user_id is not null
  union
  select m.user_id from public.properties p join public.site_units u on u.id = p.site_unit_id
    join public.memberships m on m.property_id = p.id and m.role = 'tenant'
   where u.org_id = oid
$$;
revoke execute on function public.site_org_people(uuid) from public, anon, authenticated;

/** Yeni proje ("Proje açıldı"): sakinlere bildirim. */
create or replace function public.on_site_project()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.notifications (user_id, title, body, url)
  select u, 'Yeni site projesi: ' || left(new.title, 120), coalesce(nullif(left(btrim(new.body), 240), ''), 'Proje açıldı'), '/uygulama/sitem'
  from public.site_org_people(new.org_id) u where u is distinct from auth.uid();
  return null;
end $$;
revoke execute on function public.on_site_project() from public, anon, authenticated;
drop trigger if exists on_site_project on public.site_projects;
create trigger on_site_project after insert on public.site_projects for each row execute function public.on_site_project();

/** Güncelleme eklenince: aşama ve yüzde projeye taşınır ("Tamamlandı" yüzdeyi 100 yapar); sakinlere bildirim gider —
    aşama değiştiyse başlıkta aşamanın adıyla ("Dış cephe boyası: Teklif alındı"), değişmediyse "Proje güncellendi". */
create or replace function public.on_site_project_update()
returns trigger language plpgsql security definer set search_path = public as $$
declare prev text; p public.site_projects; stage boolean; msg text;
begin
  select status into prev from public.site_projects where id = new.project_id;
  update public.site_projects
     set status = coalesce(new.status, status),
         progress = case when new.status = 'tamam' then 100 else coalesce(new.progress, progress) end
   where id = new.project_id
  returning * into p;
  stage := new.status is not null and new.status is distinct from prev;
  msg := coalesce(nullif(left(btrim(new.body), 200), ''),
                  case when cardinality(new.photos) > 0 then cardinality(new.photos) || ' yeni fotoğraf eklendi' else 'İlerleme %' || p.progress end);
  insert into public.notifications (user_id, title, body, url)
  select u, case when stage then left(p.title, 120) || ': ' || public.project_stage_tr(new.status) else 'Proje güncellendi: ' || left(p.title, 120) end,
         msg, '/uygulama/sitem'
  from public.site_org_people(new.org_id) u where u is distinct from auth.uid();
  return null;
end $$;
revoke execute on function public.on_site_project_update() from public, anon, authenticated;
drop trigger if exists on_site_project_update on public.site_project_updates;
create trigger on_site_project_update after insert on public.site_project_updates for each row execute function public.on_site_project_update();

-- ===== migration: 20261107201030_site_talep_yazisma.sql =====
-- Site talebinde yazışma: talebi açan sakin ile yönetim arasında iki yönlü mesajlar. Bugüne kadar yönetim tek bir "yanıt"
-- yazabiliyor, sakin cevap veremiyordu. Yönetim tarafında master ve "Talepler" (requests.manage) yetkisi verilen yöneticiler
-- yazar; kurumun diğer üyeleri okur. Sakin yalnız kendi açtığı talebin yazışmasını görür ve ona yazar.
-- Mesaj yazılınca karşı tarafa bildirim gider; sakin çözülmüş talebe yazarsa talep yeniden "İşlemde"ye döner.
-- Yeni tablo ve işlevler; site_requests.reply alanı olduğu gibi kalır. Eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.site_request_messages (
  id         uuid primary key default gen_random_uuid(),
  request_id uuid not null references public.site_requests(id) on delete cascade,
  org_id     uuid not null references public.organizations(id) on delete cascade,
  user_id    uuid references public.profiles(id) on delete set null default auth.uid(),
  from_mgmt  boolean not null default false,
  body       text not null check (length(btrim(body)) between 1 and 4000),
  created_at timestamptz not null default now()
);
create index if not exists site_request_messages_request on public.site_request_messages (request_id, created_at);

alter table public.site_request_messages enable row level security;
drop policy if exists not_banned on public.site_request_messages;
create policy not_banned on public.site_request_messages as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());

drop policy if exists srm_read on public.site_request_messages;
create policy srm_read on public.site_request_messages for select to authenticated
  using (public.is_org_member(org_id) or public.is_admin()
         or exists (select 1 from public.site_requests r where r.id = request_id and r.user_id = auth.uid()));
drop policy if exists srm_insert on public.site_request_messages;
create policy srm_insert on public.site_request_messages for insert to authenticated
  with check (user_id = auth.uid()
    and exists (select 1 from public.site_requests r where r.id = request_id and r.org_id = site_request_messages.org_id
                and (r.user_id = auth.uid() or public.org_can(r.org_id, 'requests.manage'))));
-- Güncelleme ve silme yok: yazışma kayıt olarak kalır.

/** Gönderen tarafı sunucu belirler: talebi açan kişi değilse yönetimdir. */
create or replace function public.guard_site_request_message()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.user_id := auth.uid();
  new.from_mgmt := not exists (select 1 from public.site_requests r where r.id = new.request_id and r.user_id = auth.uid());
  new.created_at := now();
  return new;
end $$;
revoke execute on function public.guard_site_request_message() from public, anon, authenticated;
drop trigger if exists guard_site_request_message on public.site_request_messages;
create trigger guard_site_request_message before insert on public.site_request_messages for each row execute function public.guard_site_request_message();

/** Bildirim: yönetim yazdıysa talebi açana; sakin yazdıysa Talepler yetkisi olan yönetime. Sakin çözülmüş talebe yazarsa talep yeniden açılır. */
create or replace function public.on_site_request_message()
returns trigger language plpgsql security definer set search_path = public as $$
declare r public.site_requests;
begin
  select * into r from public.site_requests where id = new.request_id;
  if new.from_mgmt then
    if r.user_id is not null and r.user_id is distinct from new.user_id then
      insert into public.notifications (user_id, title, body, url)
      values (r.user_id, 'Talebine yanıt: ' || left(r.title, 100), left(new.body, 240), '/uygulama/talepler');
    end if;
  else
    if r.status = 3 then update public.site_requests set status = 2, updated_at = now() where id = r.id; end if;
    insert into public.notifications (user_id, title, body, url)
    select u, coalesce(public.unit_label(r.unit_id) || ': ', '') || 'talebe yeni mesaj', left(r.title, 100) || ': ' || left(new.body, 200),
           '/uygulama/site/talepler'
    from public.org_people(r.org_id, 'requests.manage') u
    where u is distinct from new.user_id and public.wants(u, 'siteRequest');
  end if;
  return null;
end $$;
revoke execute on function public.on_site_request_message() from public, anon, authenticated;

/** Talep bildirimi (önceki sürümle aynı); talebi açan kişiye kendi yaptığı değişiklik için bildirim gitmez
    (sakin çözülmüş talebe yazınca talep yeniden açılır; bu ona "Talebin güncellendi" diye dönmemeli). */
create or replace function public.on_site_request()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.notifications (user_id, title, body, url)
    select u, coalesce(public.unit_label(new.unit_id) || ': ', '') || 'yeni talep', new.title, '/uygulama/site'
    from public.org_people(new.org_id, 'requests.manage') u where public.wants(u, 'siteRequest');
  elsif (new.status <> old.status or new.reply <> old.reply) and new.user_id is not null and new.user_id is distinct from auth.uid() then
    insert into public.notifications (user_id, title, body, url)
    values (new.user_id, 'Talebin güncellendi', new.title || case when new.reply <> '' then ': ' || left(new.reply, 200) else '' end, '/uygulama/sitem');
  end if;
  return null;
end $$;
drop trigger if exists on_site_request_message on public.site_request_messages;
create trigger on_site_request_message after insert on public.site_request_messages for each row execute function public.on_site_request_message();

-- ===== migration: 20261107220809_site_talep_medya.sql =====
-- Site talebine ve talep yazışmasına fotoğraf ve video eki: sakin talebi açarken, sakin ve yönetim mesaj yazarken ekler.
--   * site_requests.media ve site_request_messages.media: depo yolları (en çok 6); dosyalar sitenin klasöründedir (site-<kurum>/…).
--   * Yalnız görsel (jpg, png, webp) ve video (mp4, m4v, mov, webm) uzantıları ve yalnız talebin kendi sitesinin klasörü kabul edilir.
--   * Ek, talep açılırken yazılır; sonradan değişmez (yönetim durumu ve yanıtı güncelleyince ek bozulmaz).
--   * Mesaj yalnız dosyadan oluşabilir (metin boş olabilir; en az biri gerekir).
-- Eski kodla uyumludur: yalnız sütun ekler (varsayılan boş). Yeniden çalıştırılabilir.

alter table public.site_requests add column if not exists media text[] not null default '{}';
alter table public.site_requests drop constraint if exists site_requests_media_check;
alter table public.site_requests add constraint site_requests_media_check check (cardinality(media) <= 6);

alter table public.site_request_messages add column if not exists media text[] not null default '{}';
alter table public.site_request_messages drop constraint if exists site_request_messages_media_check;
alter table public.site_request_messages add constraint site_request_messages_media_check check (cardinality(media) <= 6);
-- Metin boş olabilir, ama metin de dosya da yoksa mesaj olmaz.
alter table public.site_request_messages drop constraint if exists site_request_messages_body_check;
alter table public.site_request_messages add constraint site_request_messages_body_check
  check (length(body) <= 4000 and (length(btrim(body)) > 0 or cardinality(media) > 0));

/** Ek yolları: kurumun klasöründe, izinli uzantıda ve tek parça dosya adı. */
create or replace function public.site_media_ok(oid uuid, media text[])
returns boolean language sql immutable set search_path = public as $$
  select not exists (
    select 1 from unnest(media) m
    where m !~ ('^site-' || oid::text || '/[A-Za-z0-9_.-]+\.(jpe?g|png|webp|mp4|m4v|mov|webm)$'))
$$;
revoke execute on function public.site_media_ok(uuid, text[]) from public, anon, authenticated;

create or replace function public.guard_site_request_media()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then
    new.media := old.media;                       -- ek talep açılırken yazılır, sonradan değişmez
    return new;
  end if;
  if not public.site_media_ok(new.org_id, new.media) then
    raise exception 'Ek dosyalar sitenin klasöründe ve görsel ya da video olmalı' using errcode = '22023';
  end if;
  return new;
end $$;
revoke execute on function public.guard_site_request_media() from public, anon, authenticated;
drop trigger if exists guard_site_request_media on public.site_requests;
create trigger guard_site_request_media before insert or update on public.site_requests for each row execute function public.guard_site_request_media();
drop trigger if exists guard_site_request_media on public.site_request_messages;
create trigger guard_site_request_media before insert on public.site_request_messages for each row execute function public.guard_site_request_media();

/** Mesaj bildirimi (önceki sürümle aynı); metin boşsa "Fotoğraf / video eklendi" yazar. */
create or replace function public.on_site_request_message()
returns trigger language plpgsql security definer set search_path = public as $$
declare r public.site_requests; txt text;
begin
  select * into r from public.site_requests where id = new.request_id;
  txt := coalesce(nullif(btrim(new.body), ''), 'Fotoğraf / video eklendi');
  if new.from_mgmt then
    if r.user_id is not null and r.user_id is distinct from new.user_id then
      insert into public.notifications (user_id, title, body, url)
      values (r.user_id, 'Talebine yanıt: ' || left(r.title, 100), left(txt, 240), '/uygulama/talepler');
    end if;
  else
    if r.status = 3 then update public.site_requests set status = 2, updated_at = now() where id = r.id; end if;
    insert into public.notifications (user_id, title, body, url)
    select u, coalesce(public.unit_label(r.unit_id) || ': ', '') || 'talebe yeni mesaj', left(r.title, 100) || ': ' || left(txt, 200),
           '/uygulama/site/talepler'
    from public.org_people(r.org_id, 'requests.manage') u
    where u is distinct from new.user_id and public.wants(u, 'siteRequest');
  end if;
  return null;
end $$;
revoke execute on function public.on_site_request_message() from public, anon, authenticated;

-- ===== migration: 20261107221145_site_proje_oylama_maliyet.sql =====
-- Site projeleri: sakin oylaması, teklifler ve faturalar.
--   * Oylama: yönetim projeyi oylamaya sunar (site_polls: Kabul / Ret, arsa payı ağırlıklı, oy hakkı malikler ya da herkes).
--     Kabul, tüm arsa payının belirlenen eşiğini geçerse proje "Onaylandı" (onay), geçmezse "Reddedildi" (red) olur;
--     %50 için "fazlası", %66 ve %80 için "en az" aranır. Süre bitince sonuç kendiliğinden uygulanır (site_project_vote_sync:
--     yönetim ve sakinlerin ekranı açılınca çağrılır; tekrar çağrılması zararsızdır), yönetim isterse erken bitirir.
--   * Aşama yine yalnız güncelleme kaydıyla değişir (bildirimli, tarihli); oylama ve sonuç da bir güncelleme kaydı bırakır.
--   * Teklifler ve faturalar (site_project_costs): firma, tutar, dosya (en çok 12 değil, tek dosya), teklifte "seçildi".
--     Fatura eklenince projenin "harcanan" tutarı faturaların toplamına eşitlenir, gider defterine (site_expenses: Onarım ve tadilat,
--     faturaya bağlı) yazılır ve sakinlere güncelleme bildirimi gider; silinince ikisi de geri alınır.
-- Eski kodla uyumludur: yeni sütun ve tablo, durum listesine yeni değerler. Yeniden çalıştırılabilir.

alter table public.site_projects drop constraint if exists site_projects_status_check;
alter table public.site_projects add constraint site_projects_status_check
  check (status in ('acildi','oylama','onay','red','teklif','yapim','askida','tamam'));
alter table public.site_project_updates drop constraint if exists site_project_updates_status_check;
alter table public.site_project_updates add constraint site_project_updates_status_check
  check (status is null or status in ('acildi','oylama','onay','red','teklif','yapim','askida','tamam'));

alter table public.site_projects add column if not exists poll_id uuid references public.site_polls(id) on delete set null;
alter table public.site_projects add column if not exists approve_pct int not null default 50;
alter table public.site_projects drop constraint if exists site_projects_approve_pct_check;
alter table public.site_projects add constraint site_projects_approve_pct_check check (approve_pct between 50 and 100);

create or replace function public.project_stage_tr(s text)
returns text language sql immutable as $$
  select case s when 'acildi' then 'Proje açıldı' when 'oylama' then 'Oylamaya sunuldu' when 'onay' then 'Sakinler onayladı'
                when 'red' then 'Sakinler reddetti' when 'teklif' then 'Teklif alındı' when 'yapim' then 'Yapıma başlandı'
                when 'askida' then 'Askıya alındı' when 'tamam' then 'Tamamlandı' else coalesce(s, '') end
$$;

/** Proje koruması (önceki sürüm + oylama bağı): kurum, oluşturan ve oluşturma zamanı değişmez; aşama yalnız güncelleme kaydıyla,
    oylama bağı (poll_id) yalnız oylama işlevleriyle değişir. */
create or replace function public.guard_site_project()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.org_id <> old.org_id then raise exception 'Proje başka siteye taşınamaz' using errcode = '42501'; end if;
  new.created_by := old.created_by;
  new.created_at := old.created_at;
  if pg_trigger_depth() <= 1 then
    new.status := old.status;                                   -- doğrudan düzenleme aşamayı değiştirmez
    if coalesce(current_setting('anahtar.proje_oylama', true), '') <> '1' then
      new.poll_id := old.poll_id; new.approve_pct := old.approve_pct;
    end if;
  end if;
  new.updated_at := now();
  return new;
end $$;

/** Oylamaya sun: "Kabul / Ret" yoklaması açar (oy hakkı voters: malik | herkes), projeyi "Oylamaya sunuldu"ya geçirir. */
create or replace function public.site_project_vote_open(pid uuid, days int, pct int default 50, voters text default 'malik')
returns uuid language plpgsql security definer set search_path = public as $$
declare p public.site_projects; poll uuid;
begin
  select * into p from public.site_projects where id = pid;
  if p.id is null then raise exception 'Proje bulunamadı' using errcode = 'P0002'; end if;
  if not public.org_can(p.org_id, 'projects.manage') then raise exception 'Yetkin yok' using errcode = '42501'; end if;
  if p.status not in ('acildi', 'teklif', 'red') then raise exception 'Proje bu aşamada oylamaya sunulamaz' using errcode = '22023'; end if;
  if days is null or days < 1 or days > 30 then raise exception 'Süre 1 ile 30 gün arasında olmalı' using errcode = '22023'; end if;
  if pct is null or pct < 50 or pct > 100 then raise exception 'Kabul eşiği %%50 ile %%100 arasında olmalı' using errcode = '22023'; end if;
  if voters is null or voters not in ('malik', 'herkes') then raise exception 'Oy hakkı geçersiz' using errcode = '22023'; end if;
  insert into public.site_polls (org_id, question, options, weighted, voters, ends_at, created_by)
  values (p.org_id, left('Proje yapılsın mı: ' || p.title, 300), array['Kabul', 'Ret'], true, voters, now() + make_interval(days => days), auth.uid())
  returning id into poll;
  perform set_config('anahtar.proje_oylama', '1', true);
  update public.site_projects set poll_id = poll, approve_pct = pct where id = pid;
  perform set_config('anahtar.proje_oylama', '', true);
  insert into public.site_project_updates (project_id, org_id, body, status, created_by)
  values (pid, p.org_id, 'Oylamaya sunuldu: kabul için tüm arsa payının ' || case when pct = 50 then '%50''sinden fazlası' else '%' || pct || ' ve üzeri' end
                        || ' gerekir; süre ' || days || ' gün.', 'oylama', auth.uid());
  return poll;
end $$;
grant execute on function public.site_project_vote_open(uuid, int, int, text) to authenticated;

/** Oylamayı sonuçlandırır (iç işlev): kabul payı eşiği geçtiyse "onay", geçmediyse "red"; bir güncelleme kaydı bırakır. */
create or replace function public.site_project_close_vote(pid uuid)
returns void language plpgsql security definer set search_path = public as $$
declare p public.site_projects; total numeric; yes numeric; no numeric; units int; voted int; ok boolean; ypct numeric; npct numeric;
begin
  select * into p from public.site_projects where id = pid for update;
  if p.id is null or p.status <> 'oylama' or p.poll_id is null then return; end if;
  select count(*), coalesce(sum(u.share), 0) into units, total from public.site_units u where u.org_id = p.org_id;
  select count(*), coalesce(sum(u.share) filter (where sv.choice = 0), 0), coalesce(sum(u.share) filter (where sv.choice = 1), 0)
    into voted, yes, no
    from public.site_votes sv join public.site_units u on u.id = sv.unit_id where sv.poll_id = p.poll_id;
  if total <= 0 then   -- arsa payı girilmemişse daire sayısına göre
    select count(*) filter (where sv.choice = 0), count(*) filter (where sv.choice = 1) into yes, no from public.site_votes sv where sv.poll_id = p.poll_id;
    total := units;
  end if;
  ypct := case when total > 0 then round(yes * 100 / total, 1) else 0 end;
  npct := case when total > 0 then round(no * 100 / total, 1) else 0 end;
  ok := total > 0 and case when p.approve_pct = 50 then yes * 100 > 50 * total else yes * 100 >= p.approve_pct * total end;
  insert into public.site_project_updates (project_id, org_id, body, status, created_by)
  values (pid, p.org_id, 'Oylama sonuçlandı: ' || case when ok then 'proje onaylandı' else 'proje onaylanmadı' end
                        || '. Kabul %' || ypct || ', ret %' || npct || ' (arsa payına göre); ' || voted || ' / ' || units || ' daire katıldı.',
          case when ok then 'onay' else 'red' end, coalesce(p.created_by, auth.uid()));
end $$;
revoke execute on function public.site_project_close_vote(uuid) from public, anon, authenticated;

/** Yönetim oylamayı süresi dolmadan bitirir. */
create or replace function public.site_project_vote_close(pid uuid)
returns void language plpgsql security definer set search_path = public as $$
declare p public.site_projects;
begin
  select * into p from public.site_projects where id = pid;
  if p.id is null then raise exception 'Proje bulunamadı' using errcode = 'P0002'; end if;
  if not public.org_can(p.org_id, 'projects.manage') then raise exception 'Yetkin yok' using errcode = '42501'; end if;
  perform public.site_project_close_vote(pid);
end $$;
grant execute on function public.site_project_vote_close(uuid) to authenticated;

/** Süresi dolan oylamaların sonucunu uygular; yönetim ve sitenin sakinleri ekranı açınca çağırır. Tekrar çağrılması zararsızdır. */
create or replace function public.site_project_vote_sync(oid uuid)
returns int language plpgsql security definer set search_path = public as $$
declare r record; n int := 0;
begin
  if not (public.is_org_member(oid) or public.is_site_resident(oid) or public.site_linked(oid) or public.is_admin()) then
    raise exception 'Yetkin yok' using errcode = '42501';
  end if;
  for r in select p.id from public.site_projects p join public.site_polls sp on sp.id = p.poll_id
            where p.org_id = oid and p.status = 'oylama' and sp.ends_at <= now() loop
    perform public.site_project_close_vote(r.id); n := n + 1;
  end loop;
  return n;
end $$;
grant execute on function public.site_project_vote_sync(uuid) to authenticated;

-- ---- Teklifler ve faturalar -----------------------------------------------------------------------------------------------
create table if not exists public.site_project_costs (
  id         uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.site_projects(id) on delete cascade,
  org_id     uuid not null references public.organizations(id) on delete cascade,
  kind       text not null check (kind in ('teklif', 'fatura')),
  vendor     text not null check (length(btrim(vendor)) between 1 and 120),
  amount     numeric not null check (amount > 0),
  spent_on   date not null default current_date,
  note       text not null default '' check (length(note) <= 500),
  file       text check (file is null or file ~ '^site-[0-9a-f-]{36}/[A-Za-z0-9_.-]+$'),
  file_name  text not null default '' check (length(file_name) <= 200),
  chosen     boolean not null default false,
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now(),
  check (file is null or position('site-' || org_id::text || '/' in file) = 1),
  check (chosen = false or kind = 'teklif')
);
create index if not exists site_project_costs_project on public.site_project_costs (project_id, created_at);
alter table public.site_expenses add column if not exists project_cost_id uuid references public.site_project_costs(id) on delete cascade;

alter table public.site_project_costs enable row level security;
drop policy if exists not_banned on public.site_project_costs;
create policy not_banned on public.site_project_costs as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());
drop policy if exists spc_read on public.site_project_costs;
create policy spc_read on public.site_project_costs for select to authenticated
  using (public.is_org_member(org_id) or public.site_linked(org_id) or public.is_admin());
drop policy if exists spc_insert on public.site_project_costs;
create policy spc_insert on public.site_project_costs for insert to authenticated
  with check (public.org_can(org_id, 'projects.manage') and created_by = auth.uid()
    and exists (select 1 from public.site_projects p where p.id = project_id and p.org_id = site_project_costs.org_id));
drop policy if exists spc_update on public.site_project_costs;
create policy spc_update on public.site_project_costs for update to authenticated
  using (public.org_can(org_id, 'projects.manage')) with check (public.org_can(org_id, 'projects.manage'));
drop policy if exists spc_delete on public.site_project_costs;
create policy spc_delete on public.site_project_costs for delete to authenticated
  using (public.org_can(org_id, 'projects.manage'));

/** Tür ve aşama kuralı: teklif oylama sürerken ve tamamlandıktan sonra eklenmez; fatura onay beklerken ya da reddedilmiş projede girilmez. */
create or replace function public.guard_site_project_cost()
returns trigger language plpgsql security definer set search_path = public as $$
declare st text;
begin
  if tg_op = 'UPDATE' then
    new.project_id := old.project_id; new.org_id := old.org_id; new.kind := old.kind; new.amount := old.amount;
    new.created_by := old.created_by; new.created_at := old.created_at;
    return new;
  end if;
  select status into st from public.site_projects where id = new.project_id;
  if new.kind = 'teklif' and st in ('oylama', 'red', 'tamam') then raise exception 'Bu aşamada teklif eklenemez' using errcode = '22023'; end if;
  if new.kind = 'fatura' and st in ('acildi', 'oylama', 'red') then raise exception 'Fatura, proje onaylandıktan sonra girilir' using errcode = '22023'; end if;
  new.created_at := now();
  return new;
end $$;
revoke execute on function public.guard_site_project_cost() from public, anon, authenticated;
drop trigger if exists guard_site_project_cost on public.site_project_costs;
create trigger guard_site_project_cost before insert or update on public.site_project_costs for each row execute function public.guard_site_project_cost();

/** Tutar metni: 228500 → "228.500" (binlik nokta, kuruşsuz; ortam diline bağlı değil). */
create or replace function public.project_tl(x numeric)
returns text language sql immutable set search_path = public as $$
  select regexp_replace(to_char(round(x)::bigint, 'FM999999999999990'), '(\d)(?=(\d{3})+$)', '\1.', 'g')
$$;
revoke execute on function public.project_tl(numeric) from public, anon, authenticated;

/** Faturalar projenin harcananını belirler (en az bir fatura varsa toplamı; hiç kalmazsa elle girilen değer korunur). */
create or replace function public.site_project_spent_sync(pid uuid)
returns void language plpgsql security definer set search_path = public as $$
declare s numeric;
begin
  select sum(amount) into s from public.site_project_costs where project_id = pid and kind = 'fatura';
  if s is not null then update public.site_projects set spent = s where id = pid; end if;
end $$;
revoke execute on function public.site_project_spent_sync(uuid) from public, anon, authenticated;

/** Eklenince: teklif seçildiyse diğerlerinin seçimi kalkar; fatura gider defterine yazılır, harcanan güncellenir; sakinlere güncelleme gider. */
create or replace function public.on_site_project_cost()
returns trigger language plpgsql security definer set search_path = public as $$
declare p public.site_projects;
begin
  select * into p from public.site_projects where id = new.project_id;
  if tg_op = 'INSERT' then
    if new.kind = 'teklif' and new.chosen then
      update public.site_project_costs set chosen = false where project_id = new.project_id and kind = 'teklif' and id <> new.id and chosen;
    end if;
    if new.kind = 'fatura' then
      insert into public.site_expenses (org_id, cat, amount, spent_on, note, receipt_path, receipt_name, created_by, project_cost_id)
      values (new.org_id, 'Onarım ve tadilat', new.amount, new.spent_on, left('Proje: ' || p.title || ' · ' || new.vendor, 500), new.file, new.file_name, new.created_by, new.id);
      perform public.site_project_spent_sync(new.project_id);
    end if;
    insert into public.site_project_updates (project_id, org_id, body, created_by)
    values (new.project_id, new.org_id,
            case when new.kind = 'teklif' then 'Teklif eklendi: ' || new.vendor || ' · ₺' || public.project_tl(new.amount)
                 else 'Fatura eklendi: ' || new.vendor || ' · ₺' || public.project_tl(new.amount) end,
            coalesce(new.created_by, p.created_by));
  elsif tg_op = 'UPDATE' then
    if new.kind = 'teklif' and new.chosen and not old.chosen then
      update public.site_project_costs set chosen = false where project_id = new.project_id and kind = 'teklif' and id <> new.id and chosen;
      insert into public.site_project_updates (project_id, org_id, body, created_by)
      values (new.project_id, new.org_id, 'Teklif seçildi: ' || new.vendor || ' · ₺' || public.project_tl(new.amount), coalesce(auth.uid(), p.created_by));
    end if;
  end if;
  return null;
end $$;
revoke execute on function public.on_site_project_cost() from public, anon, authenticated;
drop trigger if exists on_site_project_cost on public.site_project_costs;
create trigger on_site_project_cost after insert or update on public.site_project_costs for each row execute function public.on_site_project_cost();

/** Silinince (fatura): harcanan yeniden hesaplanır; gider kaydı dış anahtarla birlikte gider. */
create or replace function public.on_site_project_cost_delete()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.kind = 'fatura' and exists (select 1 from public.site_projects where id = old.project_id) then
    perform public.site_project_spent_sync(old.project_id);
  end if;
  return null;
end $$;
revoke execute on function public.on_site_project_cost_delete() from public, anon, authenticated;
drop trigger if exists on_site_project_cost_delete on public.site_project_costs;
create trigger on_site_project_cost_delete after delete on public.site_project_costs for each row execute function public.on_site_project_cost_delete();

-- ===== migration: 20261108002840_panel_aylik_veri.sql =====
-- Yönetici paneli: aylık veri (Ay / Yıl görünümü ve genel bakış grafiği).
-- 1. admin_monthly(y): seçilen yılın 12 ayı için kira hacmi (bireysel + kurum), aidat hacmi (bireysel + site), kartla ödenen tutar
--    (sanal POS; işlem ücreti ve POS maliyeti uygulamada oranlarla hesaplanır), ödenen hukuki destek ücreti, yeni kayıt.
--    Ay, ödemenin ait olduğu ay (tahakkuk ayı); hukuki ücrette ödeme günü; kayıtta hesabın açıldığı gün.
-- 2. Üyelik geliri tahmini her ay kaydedilir (admin_revenue_months): geçmişte mağaza ödemeleri tutulmadığı için tahmin bundan
--    sonra ay ay birikir; panel açıldığında o ayın tahmini yazılır (yalnız yönetici). Geçmiş aylar "veri yok" görünür.
-- Yeni tablo ve işlevler; eski kodla uyumlu, yeniden çalıştırılabilir.

create or replace function public.admin_monthly(y int)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return (
    select coalesce(jsonb_agg(jsonb_build_object(
      'month', m,
      'rent', (select coalesce(sum(amount), 0) from public.payments where kind = 'kira' and status in ('approved','partial') and month = m),
      'orgRent', public.admin_collected(array['kira','ciro'], m),
      'aidat', (select coalesce(sum(amount), 0) from public.payments where kind = 'aidat' and status in ('approved','partial') and month = m),
      'siteAidat', public.admin_collected(array['aidat','yakit','demirbas','ozel'], m),
      'card', (select coalesce(sum(amount), 0) from public.payments where method = 'pos' and status in ('approved','partial') and month = m)
            + (select coalesce(sum(case when status = 'paid' then amount else paid_amount end), 0) from public.site_charges
                where method = 'pos' and status in ('paid','partial') and month = m),
      'legal', (select coalesce(sum(price), 0) from public.legal_requests where paid_at is not null and to_char(paid_at at time zone 'Europe/Istanbul', 'YYYY-MM') = m),
      'signups', (select count(*) from public.profiles where to_char(created_at at time zone 'Europe/Istanbul', 'YYYY-MM') = m),
      'mrr', (select mrr from public.admin_revenue_months r where r.month = m),
      'payers', (select payers from public.admin_revenue_months r where r.month = m)
    ) order by m), '[]'::jsonb)
    from (select to_char(make_date(y, g, 1), 'YYYY-MM') m from generate_series(1, 12) g) months
  );
end $$;
grant execute on function public.admin_monthly(int) to authenticated;

create table if not exists public.admin_revenue_months (
  month      text primary key check (month ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  mrr        numeric not null check (mrr >= 0),
  payers     int not null default 0 check (payers >= 0),
  updated_at timestamptz not null default now()
);
alter table public.admin_revenue_months enable row level security;
drop policy if exists arm_admin on public.admin_revenue_months;
create policy arm_admin on public.admin_revenue_months for select to authenticated using (public.is_admin());
grant select on public.admin_revenue_months to authenticated;
revoke insert, update, delete on public.admin_revenue_months from anon, authenticated;

/** Bu ayın tahmini üyelik gelirini yazar (panel açılınca; yalnız yönetici, yalnız içinde bulunulan ay). */
create or replace function public.admin_revenue_save(mrr numeric, payers int)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if mrr is null or mrr < 0 or payers is null or payers < 0 then raise exception 'Tutar geçersiz' using errcode = '22023'; end if;
  insert into public.admin_revenue_months (month, mrr, payers, updated_at)
  values (to_char(now() at time zone 'Europe/Istanbul', 'YYYY-MM'), round(mrr, 2), payers, now())
  on conflict (month) do update set mrr = excluded.mrr, payers = excluded.payers, updated_at = now();
end $$;
grant execute on function public.admin_revenue_save(numeric, int) to authenticated;

-- ===== migration: 20261108004049_crm.sql =====
-- CRM (yönetici paneli): iletişime geçilen potansiyel aboneler, pipeline aşamaları ve takip hatırlatmaları.
-- 1. crm_leads: ad, telefon, e-posta, kurum, sektör, düşündüğü paket ve mülk adedi (potansiyel getiri uygulamada paket
--    fiyatından; Kurumsal için aylık tutar elle), aşama, kaynak, sonraki takip günü, son temas, kaybedilme nedeni;
--    "Bize ulaş" talebinden aktarıldıysa talep, kazanıldıysa kurum ya da hesap bağlantısı.
-- 2. crm_notes: temas notları (görüşme geçmişi); not eklenince son temas güncellenir.
-- 3. Hatırlatma (crm_reminders, her gün 09:30 İstanbul): açık aşamadaki kişi 30, 60 ya da 90 gündür temas edilmediyse ve takip
--    günü geldiyse anahtar yöneticilerine bildirim (e-posta bildirim ayarına göre). Kişiye otomatik e-posta gitmez
--    (ticari ileti için önceden izin ve İYS kaydı gerekir); kişiye e-posta panelden elle gönderilir.
-- Yalnız anahtar yöneticisi okur ve yazar. Yeni tablolar ve işlevler; eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.crm_leads (
  id              uuid primary key default gen_random_uuid(),
  name            text not null check (length(btrim(name)) between 1 and 120),
  phone           text not null default '' check (length(phone) <= 40),
  email           text not null default '' check (length(email) <= 200),
  company         text not null default '' check (length(company) <= 160),
  sector          text not null default '' check (sector in ('','bireysel','site','avm','gyo','depo','emlak','family','diger')),
  plan            text not null default 'bes' check (plan in ('tek','bes','kurumsal')),
  units           int not null default 1 check (units between 1 and 1000000),
  yearly          boolean not null default false,
  monthly_value   numeric check (monthly_value is null or monthly_value >= 0),
  stage           text not null default 'yeni' check (stage in ('yeni','iletisim','gorusme','teklif','kazanildi','kaybedildi')),
  source          text not null default 'diger' check (source in ('web','telefon','referans','etkinlik','sosyal','diger')),
  next_at         date,
  last_contact_at timestamptz,
  lost_reason     text not null default '' check (length(lost_reason) <= 300),
  note            text not null default '' check (length(note) <= 2000),
  request_id      uuid references public.support_requests(id) on delete set null,
  org_id          uuid references public.organizations(id) on delete set null,
  user_id         uuid references public.profiles(id) on delete set null,
  created_by      uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  closed_at       timestamptz
);
create index if not exists crm_leads_stage on public.crm_leads (stage, updated_at desc);
alter table public.crm_leads enable row level security;
drop policy if exists crm_admin on public.crm_leads;
create policy crm_admin on public.crm_leads for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select, insert, update, delete on public.crm_leads to authenticated;

create table if not exists public.crm_notes (
  id         uuid primary key default gen_random_uuid(),
  lead_id    uuid not null references public.crm_leads(id) on delete cascade,
  note       text not null check (length(btrim(note)) between 1 and 2000),
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);
create index if not exists crm_notes_lead on public.crm_notes (lead_id, created_at desc);
alter table public.crm_notes enable row level security;
drop policy if exists crmn_admin on public.crm_notes;
create policy crmn_admin on public.crm_notes for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select, insert, delete on public.crm_notes to authenticated;

/** Aşama değişince kapanış zamanı ve güncelleme; not eklenince son temas. */
create or replace function public.crm_touch()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_table_name = 'crm_notes' then
    update public.crm_leads set last_contact_at = new.created_at, updated_at = now() where id = new.lead_id;
    return null;
  end if;
  new.updated_at := now();
  if new.stage in ('kazanildi','kaybedildi') and (tg_op = 'INSERT' or old.stage is distinct from new.stage) then new.closed_at := now();
  elsif new.stage not in ('kazanildi','kaybedildi') then new.closed_at := null;
  end if;
  return new;
end $$;
revoke execute on function public.crm_touch() from public, anon, authenticated;
drop trigger if exists crm_leads_touch on public.crm_leads;
create trigger crm_leads_touch before insert or update on public.crm_leads for each row execute function public.crm_touch();
drop trigger if exists crm_notes_touch on public.crm_notes;
create trigger crm_notes_touch after insert on public.crm_notes for each row execute function public.crm_touch();

/** Takip hatırlatmaları: açık kişi 30 / 60 / 90 gündür temas edilmediyse ya da takip günü bugünse yöneticilere bildirim. */
create or replace function public.crm_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  with open_leads as (
    select l.*, today - (coalesce(l.last_contact_at, l.created_at) at time zone 'Europe/Istanbul')::date as idle
    from public.crm_leads l where l.stage not in ('kazanildi','kaybedildi')
  ), due as (
    select o.id, o.name, o.company,
           case when o.next_at = today then 'takip' when o.idle in (30, 60, 90) then 'sessiz-' || o.idle end as why, o.idle
    from open_leads o
    where o.next_at = today or o.idle in (30, 60, 90)
  )
  insert into public.notifications (user_id, title, body, url, tag)
  select a.user_id,
         case when d.why = 'takip' then 'CRM: bugün takip — ' || d.name else 'CRM: ' || d.name || ' ' || d.idle || ' gündür aranmadı' end,
         coalesce(nullif(d.company, '') || ' · ', '') || 'Potansiyel aboneyle yeniden iletişime geç.',
         '/admin', 'crm-' || d.id || '-' || d.why || '-' || today
  from due d cross join public.admins a
  on conflict do nothing;
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.crm_reminders(date) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-crm-reminders';
    perform cron.schedule('anahtar-crm-reminders', '30 6 * * *', 'select public.crm_reminders()');
  end if;
end $$;

-- ===== migration: 20261108042943_isletme_projesi_birlesik.sql =====
-- İşletme projesi (yıllık gider planı) ve site projeleri tek çatı altında: İşletme projesi artık "Projeler" bölümünde bir proje türüdür.
--   * site_projects.kind: proje (çatı, asansör gibi işler) | isletme (yıllık işletme projesi; gider kalemleri site_budgets'ta) | ek (ek ödenek).
--   * Her site_budgets satırı için kind=isletme bir proje satırı açılır ve bütçe değişince tutarı eşitlenir (mevcut işletme projeleri
--     bu migration'da projeye bağlanır: kurulca onaylı olanlar "Yürürlükte", diğerleri "Taslak"; sakinlere bildirim gitmez).
--   * İşletme projesi de oylamaya sunulur (site_project_vote_open); oylamada onaylanırsa kurul onay tarihi kendiliğinden yazılır
--     (site_budgets.approved_on). Taslak işletme projesini yalnız yönetim görür; oylamaya sunulunca sakinler görür.
--   * Onaylı işletme projesinin kalemleri ve paylaştırma anahtarı doğrudan değişmez: yıl ortasındaki ek maliyet "ek ödenek" olarak
--     (kind=ek, parent_id: işletme projesi, cat: gider kalemi, budget: tutar) açılır, oylamaya sunulur; onaylanırsa kalem tutarına eklenir.
--   * Teklif ve fatura yalnız kind=proje için; tür, yıl ve bağ sonradan değişmez.
-- Eski kodla uyumludur: yeni sütunlar (varsayılan proje); site_budgets olduğu gibi kalır. Yeniden çalıştırılabilir.

alter table public.site_projects add column if not exists kind text not null default 'proje';
alter table public.site_projects add column if not exists year int;
alter table public.site_projects add column if not exists parent_id uuid references public.site_projects(id) on delete cascade;
alter table public.site_projects add column if not exists cat text;
alter table public.site_projects drop constraint if exists site_projects_kind_check;
alter table public.site_projects add constraint site_projects_kind_check check (kind in ('proje', 'isletme', 'ek'));
alter table public.site_projects drop constraint if exists site_projects_kind_fields_check;
alter table public.site_projects add constraint site_projects_kind_fields_check check (
  (kind = 'proje') or (kind = 'isletme' and year between 2000 and 2100)
  or (kind = 'ek' and parent_id is not null and cat is not null and length(btrim(cat)) between 1 and 60 and budget > 0));
create unique index if not exists site_projects_isletme_year on public.site_projects (org_id, year) where kind = 'isletme';

/** Aşamanın bildirimdeki adı (türe göre): işletme projesinde "Yürürlükte", ek ödenekte "Ek ödenek onaylandı". */
create or replace function public.project_stage_label(k text, s text)
returns text language sql immutable as $$
  select case
    when k = 'isletme' and s = 'acildi' then 'Taslak'
    when k = 'isletme' and s = 'onay' then 'Onaylandı'
    when k = 'isletme' and s = 'yapim' then 'Yürürlükte'
    when k = 'isletme' and s = 'tamam' then 'Yıl kapandı'
    when k = 'ek' and s = 'onay' then 'Ek ödenek onaylandı'
    when k = 'ek' and s = 'red' then 'Ek ödenek reddedildi'
    else public.project_stage_tr(s) end
$$;
revoke execute on function public.project_stage_label(text, text) from public, anon, authenticated;

-- Taslak işletme projesini ve ek ödeneği yalnız yönetim görür; diğer projeler ve oylamaya sunulanlar sakinlere açıktır.
drop policy if exists spj_read on public.site_projects;
create policy spj_read on public.site_projects for select to authenticated
  using (public.is_org_member(org_id) or public.is_admin() or (public.site_linked(org_id) and not (kind <> 'proje' and status = 'acildi')));

/** Yeni proje: aşama "açıldı"; ek ödenek yalnız onaylı (ya da yürürlükteki) işletme projesine bağlanır, aynı kurumda. */
create or replace function public.guard_site_project_insert()
returns trigger language plpgsql security definer set search_path = public as $$
declare par public.site_projects;
begin
  new.status := 'acildi';
  if new.kind = 'ek' then
    select * into par from public.site_projects where id = new.parent_id;
    if par.id is null or par.org_id <> new.org_id or par.kind <> 'isletme' or par.status not in ('onay', 'yapim') then
      raise exception 'Ek ödenek yalnız onaylı işletme projesine açılır' using errcode = '22023';
    end if;
    new.year := par.year;
  end if;
  return new;
end $$;

/** Proje koruması (önceki sürüm + tür): tür, yıl ve bağ değişmez. */
create or replace function public.guard_site_project()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.org_id <> old.org_id then raise exception 'Proje başka siteye taşınamaz' using errcode = '42501'; end if;
  new.created_by := old.created_by;
  new.created_at := old.created_at;
  new.kind := old.kind; new.year := old.year; new.parent_id := old.parent_id; new.cat := old.cat;
  if pg_trigger_depth() <= 1 then
    new.status := old.status;                                   -- doğrudan düzenleme aşamayı değiştirmez
    if coalesce(current_setting('anahtar.proje_oylama', true), '') <> '1' then
      new.poll_id := old.poll_id; new.approve_pct := old.approve_pct;
    end if;
    if old.kind = 'isletme' then new.budget := old.budget; end if;   -- işletme projesinin tutarı bütçe kalemlerinden gelir
  end if;
  new.updated_at := now();
  return new;
end $$;

/** Yeni proje bildirimi: işletme projesi ve ek ödenek oylamaya sunulunca duyurulur (taslakta sakinlere bildirim gitmez). */
create or replace function public.on_site_project()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.kind <> 'proje' then return null; end if;
  insert into public.notifications (user_id, title, body, url)
  select u, 'Yeni site projesi: ' || left(new.title, 120), coalesce(nullif(left(btrim(new.body), 240), ''), 'Proje açıldı'), '/uygulama/sitem'
  from public.site_org_people(new.org_id) u where u is distinct from auth.uid();
  return null;
end $$;

/** Güncelleme kaydı (önceki sürümle aynı) + aşama adı türe göre. */
create or replace function public.on_site_project_update()
returns trigger language plpgsql security definer set search_path = public as $$
declare prev text; p public.site_projects; stage boolean; msg text;
begin
  select status into prev from public.site_projects where id = new.project_id;
  update public.site_projects
     set status = coalesce(new.status, status),
         progress = case when new.status = 'tamam' then 100 else coalesce(new.progress, progress) end
   where id = new.project_id
  returning * into p;
  stage := new.status is not null and new.status is distinct from prev;
  msg := coalesce(nullif(left(btrim(new.body), 200), ''),
                  case when cardinality(new.photos) > 0 then cardinality(new.photos) || ' yeni fotoğraf eklendi' else 'İlerleme %' || p.progress end);
  insert into public.notifications (user_id, title, body, url)
  select u, case when stage then left(p.title, 120) || ': ' || public.project_stage_label(p.kind, new.status) else 'Proje güncellendi: ' || left(p.title, 120) end,
         msg, '/uygulama/sitem'
  from public.site_org_people(new.org_id) u where u is distinct from auth.uid();
  return null;
end $$;

/** Bütçe satırı → işletme projesi satırı: yoksa açılır (Taslak; kurulca onaylı kayıt "Yürürlükte"), varsa tutarı eşitlenir. */
create or replace function public.site_budget_project_sync()
returns trigger language plpgsql security definer set search_path = public as $$
declare tot numeric; pid uuid;
begin
  select coalesce(sum((e ->> 'amount')::numeric), 0) into tot from jsonb_array_elements(new.items) e;
  select id into pid from public.site_projects where org_id = new.org_id and kind = 'isletme' and year = new.year;
  if pid is null then
    insert into public.site_projects (org_id, title, kind, year, budget, start_on, end_on, created_by)
    values (new.org_id, new.year || ' işletme projesi', 'isletme', new.year, tot, make_date(new.year, 1, 1), make_date(new.year, 12, 31), auth.uid())
    returning id into pid;
    if new.approved_on is not null then update public.site_projects set status = 'yapim' where id = pid; end if;   -- iç içe tetikleyici: aşama değişebilir
  else
    update public.site_projects set budget = tot where id = pid;
  end if;
  return null;
end $$;
revoke execute on function public.site_budget_project_sync() from public, anon, authenticated;
drop trigger if exists site_budget_project_sync on public.site_budgets;
create trigger site_budget_project_sync after insert or update on public.site_budgets for each row execute function public.site_budget_project_sync();

/** Onaylı işletme projesinin kalemleri ve paylaştırma anahtarı doğrudan değişmez (ek ödenek yolu vardır). */
create or replace function public.guard_site_budget()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and old.approved_on is not null and coalesce(current_setting('anahtar.isletme', true), '') <> '1'
     and (new.items is distinct from old.items or new.method is distinct from old.method) then
    raise exception 'Onaylı işletme projesi değiştirilemez; yıl ortasındaki ek maliyet için ek ödenek aç ve oylamaya sun' using errcode = '22023';
  end if;
  return new;
end $$;
revoke execute on function public.guard_site_budget() from public, anon, authenticated;
drop trigger if exists guard_site_budget on public.site_budgets;
create trigger guard_site_budget before update on public.site_budgets for each row execute function public.guard_site_budget();

/** Oylamada onay (kind isletme: kurul onay tarihi yazılır; kind ek: tutar işletme projesinin kalemine eklenir). */
create or replace function public.on_site_project_approved()
returns trigger language plpgsql security definer set search_path = public as $$
declare par public.site_projects; its jsonb;
begin
  if new.status <> 'onay' or old.status = 'onay' or new.kind = 'proje' then return null; end if;
  perform set_config('anahtar.isletme', '1', true);
  if new.kind = 'isletme' then
    update public.site_budgets set approved_on = coalesce(approved_on, current_date) where org_id = new.org_id and year = new.year;
  else
    select * into par from public.site_projects where id = new.parent_id;
    select b.items into its from public.site_budgets b where b.org_id = par.org_id and b.year = par.year;
    its := coalesce(its, '[]'::jsonb);
    if exists (select 1 from jsonb_array_elements(its) e where lower(e ->> 'cat') = lower(new.cat)) then
      select jsonb_agg(case when lower(e ->> 'cat') = lower(new.cat)
                            then jsonb_set(e, '{amount}', to_jsonb((e ->> 'amount')::numeric + new.budget)) else e end)
        into its from jsonb_array_elements(its) e;
    else
      its := its || jsonb_build_array(jsonb_build_object('cat', new.cat, 'amount', new.budget));
    end if;
    update public.site_budgets set items = its where org_id = par.org_id and year = par.year;
    insert into public.site_project_updates (project_id, org_id, body, created_by)
    values (par.id, par.org_id, 'Ek ödenek onaylandı: ' || new.cat || ' · ₺' || public.project_tl(new.budget) || '. Yıllık tutar güncellendi; daire aidatlarını yeniden hesaplayabilirsin.',
            coalesce(new.created_by, par.created_by));
  end if;
  perform set_config('anahtar.isletme', '', true);
  return null;
end $$;
revoke execute on function public.on_site_project_approved() from public, anon, authenticated;
drop trigger if exists on_site_project_approved on public.site_projects;
create trigger on_site_project_approved after update of status on public.site_projects for each row execute function public.on_site_project_approved();

/** Oylamaya sun (önceki sürüm + tür): işletme projesi ve ek ödenek de sunulur; tutarı olmayan işletme projesi sunulamaz. */
create or replace function public.site_project_vote_open(pid uuid, days int, pct int default 50, voters text default 'malik')
returns uuid language plpgsql security definer set search_path = public as $$
declare p public.site_projects; poll uuid;
begin
  select * into p from public.site_projects where id = pid;
  if p.id is null then raise exception 'Proje bulunamadı' using errcode = 'P0002'; end if;
  if not public.org_can(p.org_id, 'projects.manage') then raise exception 'Yetkin yok' using errcode = '42501'; end if;
  if p.status not in ('acildi', 'teklif', 'red') then raise exception 'Proje bu aşamada oylamaya sunulamaz' using errcode = '22023'; end if;
  if p.kind <> 'proje' and coalesce(p.budget, 0) <= 0 then raise exception 'Önce gider kalemlerini ve tutarlarını gir' using errcode = '22023'; end if;
  if days is null or days < 1 or days > 30 then raise exception 'Süre 1 ile 30 gün arasında olmalı' using errcode = '22023'; end if;
  if pct is null or pct < 50 or pct > 100 then raise exception 'Kabul eşiği %%50 ile %%100 arasında olmalı' using errcode = '22023'; end if;
  if voters is null or voters not in ('malik', 'herkes') then raise exception 'Oy hakkı geçersiz' using errcode = '22023'; end if;
  insert into public.site_polls (org_id, question, options, weighted, voters, ends_at, created_by)
  values (p.org_id, left(case p.kind when 'isletme' then 'İşletme projesi onaylansın mı: ' when 'ek' then 'Ek ödenek onaylansın mı: ' else 'Proje yapılsın mı: ' end || p.title, 300),
          array['Kabul', 'Ret'], true, voters, now() + make_interval(days => days), auth.uid())
  returning id into poll;
  perform set_config('anahtar.proje_oylama', '1', true);
  update public.site_projects set poll_id = poll, approve_pct = pct where id = pid;
  perform set_config('anahtar.proje_oylama', '', true);
  insert into public.site_project_updates (project_id, org_id, body, status, created_by)
  values (pid, p.org_id, 'Oylamaya sunuldu: kabul için tüm arsa payının ' || case when pct = 50 then '%50''sinden fazlası' else '%' || pct || ' ve üzeri' end
                        || ' gerekir; süre ' || days || ' gün.', 'oylama', auth.uid());
  return poll;
end $$;

/** Teklif ve fatura yalnız kind=proje için. */
create or replace function public.guard_site_project_cost()
returns trigger language plpgsql security definer set search_path = public as $$
declare st text; k text;
begin
  if tg_op = 'UPDATE' then
    new.project_id := old.project_id; new.org_id := old.org_id; new.kind := old.kind; new.amount := old.amount;
    new.created_by := old.created_by; new.created_at := old.created_at;
    return new;
  end if;
  select status, kind into st, k from public.site_projects where id = new.project_id;
  if k <> 'proje' then raise exception 'İşletme projesi ve ek ödenekte teklif ya da fatura girilmez; giderler gider defterinden gelir' using errcode = '22023'; end if;
  if new.kind = 'teklif' and st in ('oylama', 'red', 'tamam') then raise exception 'Bu aşamada teklif eklenemez' using errcode = '22023'; end if;
  if new.kind = 'fatura' and st in ('acildi', 'oylama', 'red') then raise exception 'Fatura, proje onaylandıktan sonra girilir' using errcode = '22023'; end if;
  new.created_at := now();
  return new;
end $$;

/** Oylama sonucu metni (önceki sürümle aynı; işletme projesi ve ek ödenekte "onaylandı"). */
create or replace function public.site_project_close_vote(pid uuid)
returns void language plpgsql security definer set search_path = public as $$
declare p public.site_projects; total numeric; yes numeric; no numeric; units int; voted int; ok boolean; ypct numeric; npct numeric; what text;
begin
  select * into p from public.site_projects where id = pid for update;
  if p.id is null or p.status <> 'oylama' or p.poll_id is null then return; end if;
  select count(*), coalesce(sum(u.share), 0) into units, total from public.site_units u where u.org_id = p.org_id;
  select count(*), coalesce(sum(u.share) filter (where sv.choice = 0), 0), coalesce(sum(u.share) filter (where sv.choice = 1), 0)
    into voted, yes, no
    from public.site_votes sv join public.site_units u on u.id = sv.unit_id where sv.poll_id = p.poll_id;
  if total <= 0 then
    select count(*) filter (where sv.choice = 0), count(*) filter (where sv.choice = 1) into yes, no from public.site_votes sv where sv.poll_id = p.poll_id;
    total := units;
  end if;
  ypct := case when total > 0 then round(yes * 100 / total, 1) else 0 end;
  npct := case when total > 0 then round(no * 100 / total, 1) else 0 end;
  ok := total > 0 and case when p.approve_pct = 50 then yes * 100 > 50 * total else yes * 100 >= p.approve_pct * total end;
  what := case p.kind when 'isletme' then 'işletme projesi' when 'ek' then 'ek ödenek' else 'proje' end;
  insert into public.site_project_updates (project_id, org_id, body, status, created_by)
  values (pid, p.org_id, 'Oylama sonuçlandı: ' || what || case when ok then ' onaylandı' else ' onaylanmadı' end
                        || '. Kabul %' || ypct || ', ret %' || npct || ' (arsa payına göre); ' || voted || ' / ' || units || ' daire katıldı.',
          case when ok then 'onay' else 'red' end, coalesce(p.created_by, auth.uid()));
end $$;

-- ---- Mevcut işletme projelerini projeye bağla (bildirimsiz) ------------------------------------------------------------
alter table public.site_projects disable trigger user;
insert into public.site_projects (org_id, title, kind, year, budget, status, progress, start_on, end_on, created_by)
select b.org_id, b.year || ' işletme projesi', 'isletme', b.year,
       coalesce((select sum((e ->> 'amount')::numeric) from jsonb_array_elements(b.items) e), 0),
       case when b.approved_on is not null then 'yapim' else 'acildi' end, 0, make_date(b.year, 1, 1), make_date(b.year, 12, 31), null
  from public.site_budgets b
 where not exists (select 1 from public.site_projects p where p.org_id = b.org_id and p.kind = 'isletme' and p.year = b.year);
alter table public.site_projects enable trigger user;

-- ===== migration: 20261108082726_abonelik_gecmisi.sql =====
-- Abonelik geçmişi, churn ve kohort (yönetici paneli → Büyüme).
-- 1. subscription_events: abonelik satırındaki her durum değişikliği bir olay olarak yazılır (tetikleyici):
--    basladi (ödeyen abone oldu), iptal (otomatik yenilemeyi kapattı; süre bitene kadar erişimi var), yeniden (yenilemeyi
--    tekrar açtı), odeme_sorunu (mağaza ödemeyi alamadı), bitti (aboneliği sona erdi = ayrıldı).
--    subscriptions tablosu yalnız bugünkü durumu tuttuğu için geçmiş buradan okunur.
-- 2. Geçmiş doldurma (yalnız tablo boşken, bir kez): sona ermiş aboneliklere bitiş tarihinde "bitti" olayı (backfill = true).
--    Başlangıç tarihleri bilinmez; ayrılıp sonra geri dönenler görünmez. Panel bunu "yaklaşık" diye belirtir.
-- 3. admin_subscription_events(): yönetici için olaylar; bugünkü durum mevcut admin_subscriptions() ile gelir
--    (churn, erken uyarı ve ödeme kohortu uygulamada hesaplanır).
-- 4. admin_cohorts(n): kayıt ayına göre kohortlar ve sonraki aylarda en az bir işlem yapan kişi sayısı (etkinlik kohortu;
--    activity tablosu geçmişi tuttuğu için geçmiş aylar da dolar).
-- Yeni tablo ve işlevler; eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.subscription_events (
  id          bigserial primary key,
  user_id     uuid not null references public.profiles(id) on delete cascade,
  kind        text not null check (kind in ('basladi','iptal','yeniden','odeme_sorunu','bitti')),
  product_id  text,
  period_type text,
  backfill    boolean not null default false,
  at          timestamptz not null default now()
);
create index if not exists subscription_events_at on public.subscription_events (at);
create index if not exists subscription_events_user on public.subscription_events (user_id, at);
alter table public.subscription_events enable row level security;
drop policy if exists subev_admin_read on public.subscription_events;
create policy subev_admin_read on public.subscription_events for select to authenticated using (public.is_admin());
grant select on public.subscription_events to authenticated;
revoke insert, update, delete on public.subscription_events from authenticated;

/** subscriptions satırı değişince olay yazar (sandbox ortamındaki deneme satın almaları sayılmaz). */
create or replace function public.subscription_log()
returns trigger language plpgsql security definer set search_path = public as $$
declare was_active boolean := tg_op = 'UPDATE' and old.active;
begin
  if coalesce(new.environment, 'production') = 'sandbox' then return null; end if;
  if new.active and not was_active then
    insert into public.subscription_events (user_id, kind, product_id, period_type) values (new.user_id, 'basladi', new.product_id, new.period_type);
  elsif was_active and not new.active then
    insert into public.subscription_events (user_id, kind, product_id, period_type) values (new.user_id, 'bitti', new.product_id, new.period_type);
  elsif new.active and tg_op = 'UPDATE' then
    if old.will_renew and not new.will_renew then
      insert into public.subscription_events (user_id, kind, product_id, period_type) values (new.user_id, 'iptal', new.product_id, new.period_type);
    elsif not old.will_renew and new.will_renew then
      insert into public.subscription_events (user_id, kind, product_id, period_type) values (new.user_id, 'yeniden', new.product_id, new.period_type);
    end if;
  end if;
  if new.billing_issue and (tg_op = 'INSERT' or not old.billing_issue) then
    insert into public.subscription_events (user_id, kind, product_id, period_type) values (new.user_id, 'odeme_sorunu', new.product_id, new.period_type);
  end if;
  return null;
end $$;
revoke execute on function public.subscription_log() from public, anon, authenticated;
drop trigger if exists subscriptions_log on public.subscriptions;
create trigger subscriptions_log after insert or update on public.subscriptions for each row execute function public.subscription_log();

-- Geçmiş doldurma: yalnız ilk kez (tabloda hiç olay yokken).
insert into public.subscription_events (user_id, kind, product_id, period_type, backfill, at)
select s.user_id, 'bitti', s.product_id, s.period_type, true, s.expires_at
from public.subscriptions s
where not s.active and s.expires_at is not null and coalesce(s.environment, 'production') <> 'sandbox'
  and not exists (select 1 from public.subscription_events);

/** Yönetici: son 3 yılın abonelik olayları (bugünkü durum mevcut admin_subscriptions() ile gelir). */
create or replace function public.admin_subscription_events()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('user_id', e.user_id, 'kind', e.kind, 'product_id', e.product_id,
      'period_type', e.period_type, 'backfill', e.backfill, 'at', e.at) order by e.at, e.id)
    from public.subscription_events e where e.at > now() - interval '3 years'), '[]'::jsonb);
end $$;
revoke execute on function public.admin_subscription_events() from public, anon;
grant execute on function public.admin_subscription_events() to authenticated;

/** Yönetici: etkinlik kohortu. Son n kayıt ayı (İstanbul saati) × rol; her ay için kohorttan en az bir işlem yapan kişi sayısı. */
create or replace function public.admin_cohorts(n int default 12)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare since date := (date_trunc('month', now() at time zone 'Europe/Istanbul') - make_interval(months => greatest(1, least(n, 36)) - 1))::date;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return coalesce((
    with c as (
      select p.id, p.role, to_char(p.created_at at time zone 'Europe/Istanbul', 'YYYY-MM') as cohort
      from public.profiles p
      where (p.created_at at time zone 'Europe/Istanbul')::date >= since
        and not exists (select 1 from public.admins a where a.user_id = p.id)
    ), size as (
      select cohort, role, count(*) as n from c group by cohort, role
    ), act as (
      select c.cohort, c.role, to_char(a.at at time zone 'Europe/Istanbul', 'YYYY-MM') as month, count(distinct c.id) as n
      from c join public.activity a on a.actor = c.id
      where (a.at at time zone 'Europe/Istanbul')::date >= since
      group by 1, 2, 3
    )
    select jsonb_agg(jsonb_build_object('cohort', s.cohort, 'role', s.role, 'size', s.n,
             'active', coalesce((select jsonb_object_agg(x.month, x.n) from act x where x.cohort = s.cohort and x.role = s.role), '{}'::jsonb))
           order by s.cohort, s.role)
    from size s), '[]'::jsonb);
end $$;
revoke execute on function public.admin_cohorts(int) from public, anon;
grant execute on function public.admin_cohorts(int) to authenticated;

-- ===== migration: 20261110175346_tek_giris_rol_ekleme.sql =====
-- tek giris rol ekleme
-- 1) Kiracı ve site sakini hesabı yalnız geçerli davet koduyla açılır (boş/sahte hesapların önüne geçer).
-- 2) Hesap içinden "mülk sahibi özelliğini ekle": kiracı hesabı mülk sahibi olur; deneme süresi o andan başlar (hesap başına bir kez).
-- Eski kodla uyumlu: yeni sütun boş kalır, yeni işlevleri yalnız yeni arayüz çağırır. Kayıt kuralı yalnız Auth servisi üzerinden gelen
-- kayıtlara uygulanır; acil durumda kapatmak için: alter database postgres set anahtar.signup_code = 'off';

alter table public.profiles add column if not exists landlord_since timestamptz;

/** Kayıt için geçerli davet kodu mu? Kiracı daveti (kullanılmamış, süresi dolmamış) ya da site dairesi kodu (kullanılmamış). */
create or replace function public.signup_code_ok(invite_code text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(length(btrim(coalesce(invite_code, ''))) between 6 and 12 and (
    exists (select 1 from public.invites i where i.code = upper(btrim(invite_code)) and i.role = 'tenant'
            and i.accepted_by is null and i.expires_at > now())
    or exists (select 1 from public.site_residents r where r.code = upper(btrim(invite_code)) and r.user_id is null)), false)
$$;
grant execute on function public.signup_code_ok(text) to anon, authenticated;

/** Kayıt kuralı açık mı? (Veritabanı ayarı 'off' ise kapalı.) */
create or replace function public.signup_code_required()
returns boolean language sql stable as $$
  select coalesce(current_setting('anahtar.signup_code', true), '') <> 'off'
$$;

-- Yeni hesap: profil satırı. Kiracı (ve site sakini) hesabı için üst veride geçerli davet kodu (invite) aranır.
-- Denetim yalnız Auth servisinin açtığı kayıtlarda yapılır (session_user = supabase_auth_admin); SQL ile elle eklenen satırlar etkilenmez.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  r text := case new.raw_user_meta_data ->> 'role' when 'landlord' then 'landlord' when 'team' then 'team' else 'tenant' end;
begin
  if r = 'tenant' and session_user = 'supabase_auth_admin' and public.signup_code_required()
     and not public.signup_code_ok(new.raw_user_meta_data ->> 'invite') then
    raise exception 'Kiracı ve site sakini hesabı için geçerli bir davet kodu gerekir' using errcode = '42501';
  end if;
  insert into public.profiles (id, role, name, lang)
  values (
    new.id, r,
    coalesce(new.raw_user_meta_data ->> 'name', split_part(new.email, '@', 1)),
    coalesce(new.raw_user_meta_data ->> 'lang', 'tr')
  )
  on conflict (id) do nothing;
  return new;
end $$;

-- Rol, ek deneme günü ve mülk sahipliği başlangıcı kullanıcı tarafından değiştirilemez (yalnız sunucu içi işlemler).
create or replace function public.guard_profile()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and coalesce(current_setting('anahtar.system', true), '') <> '1'
     and (new.role is distinct from old.role or new.landlord_since is distinct from old.landlord_since) then
    raise exception 'Hesap rolü değiştirilemez' using errcode = '42501';
  end if;
  if auth.uid() is not null and not public.is_admin() and new.extra_trial_days is distinct from old.extra_trial_days then
    raise exception 'Deneme süresi değiştirilemez' using errcode = '42501';
  end if;
  return new;
end $$;

/** Hesaba mülk sahibi özelliğini ekler: kiracı (ya da site sakini) hesabı mülk sahibi olur, kiracı ve site bağları aynen kalır.
    Deneme süresi bu andan başlar ve hesap başına bir kez verilir. Ekip hesabı mülk sahibine dönüşmez. */
create or replace function public.add_landlord_role()
returns text language plpgsql security definer set search_path = public as $$
declare p public.profiles;
begin
  select * into p from public.profiles where id = auth.uid();
  if p.id is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.is_banned() then raise exception 'Hesap askıya alındı' using errcode = '42501'; end if;
  if p.role = 'landlord' then return 'landlord'; end if;
  if p.role = 'team' then raise exception 'Ekip hesabı mülk sahibi hesabına dönüştürülemez' using errcode = '22023'; end if;
  perform set_config('anahtar.system', '1', true);
  update public.profiles set role = 'landlord', landlord_since = coalesce(landlord_since, now()) where id = p.id;
  perform set_config('anahtar.system', '', true);
  return 'landlord';
end $$;
revoke execute on function public.add_landlord_role() from public, anon;
grant execute on function public.add_landlord_role() to authenticated;

-- Erişim durumu: deneme başlangıcı landlord_since (varsa). Geri kalanı önceki sürümle aynı.
create or replace function public.access_state(uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  p public.profiles;
  s public.subscriptions;
  o public.organizations;
  subscribed boolean;
  trial_end timestamptz;
  plan text;
  cf timestamptz := public.card_trial_from();
  card boolean;
  started timestamptz;
begin
  select * into p from public.profiles where id = uid;
  if p.id is null then return jsonb_build_object('access', false); end if;
  select * into s from public.subscriptions where user_id = uid;
  -- Deneme başlangıcı: hesap sonradan mülk sahibi olduysa o an (landlord_since), değilse hesabın açılışı.
  started := coalesce(p.landlord_since, p.created_at);
  o := public.master_org(uid);
  subscribed := s.user_id is not null and s.active and (s.expires_at is null or s.expires_at > now());
  -- Kartlı deneme: kesimden sonra açılan hesapların uygulama içi denemesi yoktur.
  card := cf is not null and started >= cf;
  trial_end := case when card then null else started + make_interval(days => public.trial_days() + coalesce(p.extra_trial_days, 0)) end;
  plan := case when o.id is not null then 'kurumsal' when subscribed then public.plan_of(s.product_id)
                when coalesce(now() < trial_end, false) then 'trial' else null end;
  return jsonb_build_object(
    'role', p.role,
    'access', p.role in ('tenant','team') or subscribed or coalesce(now() < trial_end, false)
              or exists (select 1 from public.org_members m join public.organizations x on x.id = m.org_id
                         where m.user_id = uid and x.status = 'active' and (x.contract_until is null or x.contract_until >= current_date)),
    'subscribed', subscribed,
    'inTrial', not subscribed and coalesce(now() < trial_end, false),
    'trialEnds', trial_end,
    'trialDays', public.trial_days(),
    'cardTrial', card,
    'plan', plan,
    'units', case when o.id is not null then o.units
                  when subscribed and public.product_units(s.product_id) is not null then public.product_units(s.product_id)
                  else public.plan_units(plan) end,
    'org', o.id,
    'trialPeriod', coalesce(subscribed and s.period_type in ('trial','intro'), false),
    'expiresAt', s.expires_at,
    'store', s.store,
    'productId', s.product_id,
    'willRenew', coalesce(s.will_renew, false),
    'billingIssue', coalesce(s.billing_issue, false)
  );
end $$;

-- ===== migration: 20261110211504_genel_kurul_herkes.sql =====
-- Genel kurul çağrısı: katılım durumu her sakine sorulur (malik ve kiracı).
-- Sorun: yanıtı yalnız dairenin maliki verebiliyordu (site_meeting_reply ve ekran). Sakinleri kiracı olarak kayıtlı sitelerde
-- (malik uygulamada yok, yönetim daireyi kiracıyla eşledi) hiç kimseye katılım sorusu çıkmıyordu; bildirim de yalnız maliklere gidiyordu.
-- 1. site_meeting_replies.role: yanıt dairedeki rolüyle saklanır; malik ve kiracı aynı dairede ayrı yanıt verir (birbirini ezmez).
--    Birincil anahtar (meeting_id, unit_id, role). Eski yanıtlar malik yanıtıdır (yalnız malik yanıt verebiliyordu).
-- 2. site_meeting_reply: dairede kaydı olan her sakin (malik ya da kiracı) kendi rolüyle yanıt verir. Vekâlet yalnız malik içindir
--    (kat malikleri kurulunda oy malikindir); kiracı katılacak / katılmayacak bildirir.
-- 3. Çağrı bildirimi tüm sakinlere gider (malik ve kiracı).
-- Yeter sayı ve toplantı paketi (hazirun) malik yanıtlarıyla hesaplanır; kiracı yanıtları bilgi içindir. Yeniden çalıştırılabilir.

alter table public.site_meeting_replies add column if not exists role text not null default 'malik';
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'site_meeting_replies_role_check') then
    alter table public.site_meeting_replies add constraint site_meeting_replies_role_check check (role in ('malik','kiraci'));
  end if;
  if (select count(*) from pg_constraint c join unnest(c.conkey) k on true
      where c.conrelid = 'public.site_meeting_replies'::regclass and c.contype = 'p') <> 3 then
    alter table public.site_meeting_replies drop constraint if exists site_meeting_replies_pkey;
    alter table public.site_meeting_replies add constraint site_meeting_replies_pkey primary key (meeting_id, unit_id, role);
  end if;
end $$;

create or replace function public.site_meeting_reply(mid uuid, unit uuid, answer text, proxy text default '')
returns void language plpgsql security definer set search_path = public as $$
declare m public.site_meetings; r text;
begin
  select * into m from public.site_meetings where id = mid;
  if m.id is null then raise exception 'Toplantı bulunamadı' using errcode = 'P0002'; end if;
  r := public.site_role(unit);
  if public.is_banned() or r is null or r not in ('malik','kiraci')
     or not exists (select 1 from public.site_units where id = unit and org_id = m.org_id) then
    raise exception 'Yalnız dairenin sakini yanıt verebilir' using errcode = '42501';
  end if;
  if m.status <> 'cagrildi' then raise exception 'Toplantı kapandı' using errcode = '22023'; end if;
  if answer not in ('katilacak','katilmayacak','vekalet') then raise exception 'Yanıt geçersiz' using errcode = '22023'; end if;
  if answer = 'vekalet' and r <> 'malik' then raise exception 'Vekâlet yalnız malik içindir' using errcode = '22023'; end if;
  if answer = 'vekalet' and length(btrim(coalesce(proxy, ''))) < 2 then raise exception 'Vekilin adını yaz' using errcode = '22023'; end if;
  insert into public.site_meeting_replies (meeting_id, unit_id, org_id, user_id, role, answer, proxy_name, updated_at)
  values (mid, unit, m.org_id, auth.uid(), r, answer, case when answer = 'vekalet' then left(btrim(proxy), 120) else '' end, now())
  on conflict (meeting_id, unit_id, role) do update set user_id = excluded.user_id, answer = excluded.answer,
    proxy_name = excluded.proxy_name, updated_at = now();
end $$;
revoke execute on function public.site_meeting_reply(uuid, uuid, text, text) from public, anon;
grant execute on function public.site_meeting_reply(uuid, uuid, text, text) to authenticated;

/** Bildirim: çağrı tüm sakinlere (malik ve kiracı), yoklama oy verebileceklere gider. */
create or replace function public.on_site_meeting()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.notifications (user_id, title, body, url)
  select distinct r.user_id, 'Genel kurul çağrısı: ' || new.title,
         to_char(new.held_at at time zone 'Europe/Istanbul', 'DD.MM.YYYY HH24:MI') || case when new.place <> '' then ' · ' || new.place else '' end
           || ' · Katılım durumunu bildir.',
         '/uygulama/sitem'
  from public.site_residents r where r.org_id = new.org_id and r.user_id is not null and r.role in ('malik','kiraci');
  return new;
end $$;

-- ===== migration: 20261110211605_hesap_rolleri.sql =====
-- Yönetici paneli → Hesaplar: bir hesabın tüm rolleri. Tek giriş ile bir kişi aynı anda mülk sahibi, kiracı, site sakini (malik / kiracı),
-- site ya da portföy yöneticisi ve ekip üyesi olabilir; profiles.role yalnız birini tutar.
-- admin_user_roles(): her hesap için rol listesi [{k, org, sector}] (k: admin | landlord | tenant | site_malik | site_kiraci | org | team).
-- Yalnız anahtar yöneticisi. Yeni işlev; eski kodla uyumlu, yeniden çalıştırılabilir.
create or replace function public.admin_user_roles()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return coalesce((
    with r as (
      select a.user_id as uid, 'admin' as k, null::text as org, null::text as sector from public.admins a
      union select p.id, 'landlord', null, null from public.profiles p
        where p.role = 'landlord' or exists (select 1 from public.properties x where x.owner_id = p.id)
      union select m.user_id, 'tenant', null, null from public.memberships m where m.role = 'tenant'
      union select s.user_id, case when s.role = 'malik' then 'site_malik' else 'site_kiraci' end, o.name, o.sector
        from public.site_residents s join public.organizations o on o.id = s.org_id where s.user_id is not null
      union select om.user_id, 'org', o.name, o.sector from public.org_members om join public.organizations o on o.id = om.org_id
      union select t.member_id, 'team', null, null from public.team_members t
      union select p.id, 'team', null, null from public.profiles p where p.role = 'team'
    )
    select jsonb_object_agg(uid, roles) from (
      select uid, jsonb_agg(jsonb_build_object('k', k, 'org', org, 'sector', sector) order by k, org) as roles from r group by uid
    ) g), '{}'::jsonb);
end $$;
revoke execute on function public.admin_user_roles() from public, anon;
grant execute on function public.admin_user_roles() to authenticated;

-- ===== migration: 20261111191654_paket_bildirim_tekrar.sql =====
-- paket bildirim tekrar
-- admin_set_plan: aynı "Paketin tanımlandı" bildirimi 10 dakika içinde ikinci kez eklenmez (etiket saniyeye göre değiştiği için ikinci çağrı yeni satır açıyordu).
-- İşlevin geri kalanı 20261101195349_eposta_bildirimleri ile aynı.
create or replace function public.admin_set_plan(uid uuid, plan text, until timestamptz, why text, unit_count int default null, sec text default null)
returns void language plpgsql security definer set search_path = public as $$
declare pid text; nm text; gone int; msg text;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if coalesce(plan, '') = '' then
    delete from public.subscriptions where user_id = uid and store = 'admin';
    get diagnostics gone = row_count;
    if gone > 0 then
      insert into public.notifications (user_id, title, body, url, tag)
      values (uid, 'Paketin kaldırıldı', 'Hesabına tanımlanan paket kaldırıldı. Sorun olduğunu düşünüyorsan info@anahtar.io adresine yazabilirsin.',
              '/uygulama/ayarlar', 'bill-planoff-' || floor(extract(epoch from clock_timestamp()))::text)
      on conflict do nothing;
    end if;
  elsif plan not in ('tek','bes','kurumsal') then
    raise exception 'Geçersiz paket' using errcode = '22023';
  else
    if plan in ('tek','bes') then
      if unit_count is null or unit_count < 1 or unit_count > 9 then
        raise exception 'Mülk adedi 1-9 olmalı' using errcode = '22023';
      end if;
      sec := null;
      pid := plan || '_' || unit_count || '_aylik';
    else
      if unit_count is null or unit_count < 1 or unit_count > 1000000 then
        raise exception 'Mülk adedi gerekli' using errcode = '22023';
      end if;
      if sec is null or sec not in ('site','avm','gyo','depo','emlak','family','diger') then
        raise exception 'Sektör gerekli' using errcode = '22023';
      end if;
      pid := 'kurumsal';
    end if;
    insert into public.subscriptions (user_id, entitlement, product_id, store, expires_at, active, will_renew, units, sector, updated_at)
    values (uid, 'pro', pid, 'admin', until, true, false, unit_count, sec, now())
    on conflict (user_id) do update set product_id = excluded.product_id, store = 'admin', expires_at = excluded.expires_at,
      active = true, will_renew = false, billing_issue = false, units = excluded.units, sector = excluded.sector, updated_at = now();
    nm := case plan when 'tek' then 'Başlangıç' when 'bes' then 'Profesyonel' else 'Kurumsal' end;
    msg := 'Hesabına ' || nm || ' paketi tanımlandı · ' || unit_count || ' mülk'
              || case when until is null then ' · süresiz' else ' · bitiş ' || to_char(until at time zone 'Europe/Istanbul', 'DD.MM.YYYY') end || '.';
    -- Aynı paket kısa sürede yeniden tanımlanırsa (çift tıklama, tekrar deneme) aynı bildirim ikinci kez eklenmez.
    if not exists (select 1 from public.notifications where user_id = uid and title = 'Paketin tanımlandı' and body = msg
                   and created_at > now() - interval '10 minutes') then
    insert into public.notifications (user_id, title, body, url, tag)
    values (uid, 'Paketin tanımlandı',
            msg,
            '/uygulama/ayarlar', 'bill-plan-' || floor(extract(epoch from clock_timestamp()))::text || '-' || substr(md5(msg), 1, 6))
    on conflict do nothing;
    end if;
  end if;
  perform public.audit('plan.set', uid::text, jsonb_build_object('plan', nullif(plan, ''), 'until', until, 'reason', why,
    'units', unit_count, 'sector', sec));
end $$;
grant execute on function public.admin_set_plan(uuid, text, timestamptz, text, int, text) to authenticated;

-- ===== migration: 20261111204649_ic_islev_yetkileri.sql =====
-- İç işlevlerin yetkisi: yalnız zamanlanmış iş (pg_cron) ve sunucu içi çağrılar için.
-- Sorun: daily_reminders, billing_reminders, access_state (ve audit için anon) için yalnız "public"ten yetki kaldırılmıştı; Supabase anon ve authenticated
-- rollerine ayrıca doğrudan EXECUTE verdiği için bu işlevler herkese açık anahtarla /rpc üzerinden çağrılabiliyordu
-- (istenen tarihle hatırlatma tetikleyip kullanıcılara toplu bildirim/e-posta göndermek; başka bir kullanıcının paket ve deneme durumunu okumak).
-- Uygulama bu işlevleri doğrudan çağırmaz ve güvenlik kurallarında (RLS) kullanılmazlar; my_access ve has_access access_state'i
-- sahibinin yetkisiyle çağırır. Yeniden çalıştırılabilir.
revoke execute on function public.daily_reminders(date) from public, anon, authenticated;
revoke execute on function public.billing_reminders(date) from public, anon, authenticated;
revoke execute on function public.access_state(uuid) from public, anon, authenticated;
-- Yönetici işlem kaydı yazıcısı: authenticated'dan kaldırılmıştı, anon'dan kaldırılmamıştı (oturumsuz biri kayda sahte satır ekleyebilirdi).
revoke execute on function public.audit(text, text, jsonb) from public, anon, authenticated;

-- ===== migration: 20261111205610_kimlik_bicimi.sql =====
-- Metin kimliklere biçim kuralı: yalnız harf, rakam ve _ : . - (en çok 80); __proto__, constructor, prototype yasak.
-- Neden: istemci kayıtları kimlikle anahtarlanmış nesnelerde tutar (S.props[id] …). Kimliği "__proto__" olan bir mülk (API üzerinden
-- açılıp kiracıya paylaşılırsa) kiracının tarayıcısında nesne prototipini değiştirebilirdi (prototip kirlenmesi; CodeQL uyarıları).
-- Mevcut kayıtlar kurala uyuyor (production'da denetlendi); kural yalnız yeni ve değişen satırlarda uygulanır (NOT VALID). Yeniden çalıştırılabilir.
do $$
declare t text;
begin
  foreach t in array array['properties','rent_history','requests','messages','documents','expenses'] loop
    if not exists (select 1 from pg_constraint where conname = t || '_id_bicim') then
      execute format('alter table public.%I add constraint %I check (id ~ ''^[A-Za-z0-9_:.-]{1,80}$'' and id not in (''__proto__'',''constructor'',''prototype'')) not valid', t, t || '_id_bicim');
    end if;
  end loop;
end $$;

-- ===== migration: 20261113134007_yetki_duzeltmeleri.sql =====
-- yetki düzeltmeleri (üretim öncesi güvenlik denetimi, 2026-11-13)
-- Yeniden çalıştırılabilir. Eski istemciyle de çalışır: istemci yalnızca memberships.display_name/phone günceller, system mesajı yazmaya devam eder.
-- Bu dosyadaki her delik için tests/yetki-duzeltmeleri.sql.spec.mjs rol rol (kiracı, mülk sahibi, yönetici ekip üyesi, site sakini, anon) deneme yapar.

-- ---------------------------------------------------------------------
-- 1. Üyelik rolü yükseltme: kiracı kendi memberships satırını "landlord" yapabiliyordu.
--    Satırı kendi güncelleyebilir (politika aynı kaldı) ama yalnız ad ve telefon sütunlarını; rol, mülk, kullanıcı ve e-posta
--    istemciden değişmez. Tetikleyici ikinci kat: sunucu işlevleri (accept_invite vb., security definer) ve service_role geçer.
-- ---------------------------------------------------------------------
drop policy if exists memberships_update on public.memberships;
create policy memberships_update on public.memberships for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
revoke update on public.memberships from authenticated;
grant update (display_name, phone) on public.memberships to authenticated;

create or replace function public.guard_membership() returns trigger
language plpgsql set search_path = public as $$
begin
  -- current_user: istemci isteğinde 'authenticated'; security definer işlevlerde işlevin sahibi; service_role'de 'service_role'.
  if current_user in ('authenticated', 'anon')
     and (new.role is distinct from old.role or new.property_id is distinct from old.property_id or new.user_id is distinct from old.user_id
          or new.email is distinct from old.email or new.created_at is distinct from old.created_at) then
    raise exception 'Üyelik rolü, mülkü ve kullanıcısı değiştirilemez' using errcode = '42501';
  end if;
  return new;
end $$;
revoke execute on function public.guard_membership() from public, anon;
drop trigger if exists guard_membership on public.memberships;
create trigger guard_membership before update on public.memberships for each row execute function public.guard_membership();

-- ---------------------------------------------------------------------
-- 2. site_report: oturumsuz çağrı yönetim denetimini atlıyordu (auth.uid() boşsa denetim yoktu).
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.site_report(oid uuid, period text, ref date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  d0 date := case when period = 'year' then date_trunc('year', ref)::date else date_trunc('month', ref)::date end;
  d1 date := case when period = 'year' then (date_trunc('year', ref) + interval '1 year')::date else (date_trunc('month', ref) + interval '1 month')::date end;
  m0 text := to_char(d0, 'YYYY-MM');
  m1 text := to_char(d1 - 1, 'YYYY-MM');
  yr int := extract(year from d0)::int;
begin
  -- Oturum şart: oturumsuz (anon) çağrı geçemez. Yalnız sunucu içi çağrılar (service_role, pg_cron, SQL) oturumsuz çalışır.
  if auth.uid() is null then
    if coalesce(nullif(current_setting('role', true), 'none'), session_user) not in ('service_role', 'postgres', 'supabase_admin')
       and coalesce(current_setting('request.jwt.claim.role', true), '') <> 'service_role' then
      raise exception 'Oturum açılmamış' using errcode = '42501';
    end if;
  elsif not public.org_can(oid, 'reports.view') and not public.is_admin() then
    raise exception 'Rapor yetkin yok' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'org', (select name from public.organizations where id = oid),
    'sector', (select sector from public.organizations where id = oid),
    'period', period, 'from', d0, 'to', d1 - 1,
    'units', (select count(*) from public.site_units where org_id = oid),
    'charges', (select coalesce(jsonb_agg(x order by x.kind), '[]'::jsonb) from (
        select kind, sum(amount) as charged,
               sum(case when status = 'paid' then amount when status in ('partial') then paid_amount else 0 end) as collected
        from public.site_charges where org_id = oid and month between m0 and m1 group by kind) x),
    'expenses', (select coalesce(jsonb_agg(x order by x.total desc), '[]'::jsonb) from (
        select cat, sum(amount) as total from public.site_expenses where org_id = oid and spent_on >= d0 and spent_on < d1 group by cat) x),
    'budget', (select case when b.org_id is null then null else jsonb_build_object('year', b.year, 'approved_on', b.approved_on,
                 'items', b.items, 'total', (select coalesce(sum((i ->> 'amount')::numeric), 0) from jsonb_array_elements(b.items) i)) end
               from (select 1) one left join public.site_budgets b on b.org_id = oid and b.year = yr),
    'debtors', (select coalesce(jsonb_agg(x order by x.unpaid desc), '[]'::jsonb) from (
        select public.unit_label(unit_id) as unit, sum(amount - case when status = 'partial' then paid_amount else 0 end) as unpaid
        from public.site_charges where org_id = oid and status <> 'paid' and month <= m1
          and (date_trunc('month', to_date(month, 'YYYY-MM')) + interval '1 month')::date <= least(d1, current_date)
        group by unit_id order by 2 desc limit 20) x),
    'requests', jsonb_build_object(
        'opened', (select count(*) from public.site_requests where org_id = oid and created_at >= d0 and created_at < d1),
        'open', (select count(*) from public.site_requests where org_id = oid and status < 3)),
    -- Dolar karşılıkları (rapor_dolar_karsiligi): her işlem kendi gününün TCMB satış kuruyla; TL kur farkı bilgi satırı.
    'usd', public.site_report_fx(oid, m0, m1, d0, d1, 'USD'),
    'fx_diff_try', (public.site_report_fx(oid, m0, m1, d0, d1, 'TRY') ->> 'fx_diff')::numeric);
end $function$;

-- ---------------------------------------------------------------------
-- 3. Engelleme: "system" mesajı engelleyen kişinin ekranında süzülmüyordu; engellenen kişi system rolüyle mesaj yazıp engeli aşabiliyordu.
--    Uygulama system mesajlarını (talep durumu, ödeme onayı vb.) hâlâ istemciden yazar; bu yüzden ekleme politikası aynı kalır,
--    okuma politikası ise artık by_user dolu her satırı (system dahil) engelleyen için gizler. Sunucunun yazdığı system mesajı
--    (by_user boş) herkese görünür.
-- ---------------------------------------------------------------------
drop policy if exists messages_select on public.messages;
create policy messages_select on public.messages for select to authenticated
  using (public.is_member(property_id) and public.member_role(property_id) <> 'accountant'
         and (by_user is null or not exists (select 1 from public.user_blocks b where b.user_id = (select auth.uid()) and b.blocked = messages.by_user)));

-- ---------------------------------------------------------------------
-- 4. Belge: güncellemede WITH CHECK yoktu ve property_id değiştirilebiliyordu (belgeyi başkasının mülküne taşıyıp listesine sızdırma).
-- ---------------------------------------------------------------------
create or replace function public.guard_document_property() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.property_id is distinct from old.property_id then
    raise exception 'Belge başka bir mülke taşınamaz' using errcode = '42501';
  end if;
  return new;
end $$;
revoke execute on function public.guard_document_property() from public, anon;
drop trigger if exists guard_document_property on public.documents;
create trigger guard_document_property before update on public.documents for each row execute function public.guard_document_property();

drop policy if exists documents_update on public.documents;
create policy documents_update on public.documents for update to authenticated
  using ((uploaded_by = (select auth.uid()))
         or ((public.is_owner(property_id) or public.member_role(property_id) = 'agent') and public.review_ok('document', property_id, id)))
  with check ((uploaded_by = (select auth.uid()) and public.is_member(property_id))
         or ((public.is_owner(property_id) or public.member_role(property_id) = 'agent') and public.review_ok('document', property_id, id)));

-- ---------------------------------------------------------------------
-- 5. Mülk kimliği: "site-<kurum>" ve "hukuk-<kullanıcı>" depolama klasörleriyle çakışabiliyordu (mülk kimliği = klasör adı;
--    böyle bir mülk açan kişi o klasörün "üyesi/sahibi" sayılıp dosyaları okuyup silebilirdi). Büyük/küçük harf duyarsız yasak.
--    Üretimde eşleşen satır yok (denetlendi); satır yoksa kural doğrulanır, varsa yalnız yeni ve değişen satırlara uygulanır.
-- ---------------------------------------------------------------------
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'properties_id_onek' and conrelid = 'public.properties'::regclass) then
    alter table public.properties add constraint properties_id_onek check (id !~* '^(site|hukuk)-') not valid;
  end if;
  if not exists (select 1 from public.properties where id ~* '^(site|hukuk)-') then
    alter table public.properties validate constraint properties_id_onek;
  end if;
end $$;

-- properties.org_id istemciden verilebiliyordu: başkasının kurumuna mülk bağlanıp kurumun mülk sayısı/bildirimleri kirletilebilirdi.
-- İstemci yalnız kendisinin yöneticisi (master) olduğu etkin kuruma bağlayabilir; sunucu işlevleri ve service_role geçer.
create or replace function public.guard_property_org() returns trigger
language plpgsql set search_path = public as $$
begin
  if current_user not in ('authenticated', 'anon') then return new; end if;
  if new.org_id is null or (tg_op = 'UPDATE' and new.org_id is not distinct from old.org_id) then return new; end if;
  if exists (select 1 from public.org_members m join public.organizations o on o.id = m.org_id
              where m.user_id = new.owner_id and m.is_master and o.id = new.org_id and o.status = 'active') then
    return new;
  end if;
  raise exception 'Mülk bu kuruma bağlanamaz' using errcode = '42501';
end $$;
revoke execute on function public.guard_property_org() from public, anon;
drop trigger if exists guard_property_org on public.properties;
create trigger guard_property_org before insert or update of org_id on public.properties for each row execute function public.guard_property_org();

-- ---------------------------------------------------------------------
-- 6. team_remove: kendi kimliğini "member" verip başkasının "owner" kimliğini yazan kişi, o mülk sahibinin etkinlik akışına sahte
--    "ekip üyesi çıkarıldı" kaydı ekleyebiliyordu (hiçbir üyelik silinmese de). Kayıt artık yalnız gerçek bir silmede yazılır.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.team_remove(member uuid, owner uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare own uuid := coalesce(owner, auth.uid()); gone int;
begin
  if auth.uid() is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if own <> auth.uid() and member <> auth.uid() then raise exception 'Yetki yok' using errcode = '42501'; end if;
  delete from public.team_members where owner_id = own and member_id = member;
  get diagnostics gone = row_count;
  delete from public.memberships m using public.properties p
   where m.property_id = p.id and p.owner_id = own and m.user_id = member and m.role in ('agent','accountant','staff');
  -- Etkinlik kaydı yalnız gerçekten bir ekip üyeliği kaldırıldıysa yazılır (başkasının akışına sahte kayıt eklenemez).
  if gone > 0 then
    perform public.log_activity(null, 'team', 'remove', member::text, '{}'::jsonb, own);
  end if;
end $function$;

-- ===== migration: 20261113134213_anon_islev_yetkileri.sql =====
-- anon işlev yetkileri (üretim öncesi güvenlik denetimi, 2026-11-13)
-- Sorun: Supabase, public şemasındaki her yeni işleve anon ve authenticated rollerine doğrudan EXECUTE verir ve Postgres ayrıca PUBLIC'e verir.
-- 179 security definer işlevin 110'una oturumsuz (anon) çağrı yapılabiliyordu; yalnız altısı bilerek herkese açıktır.
-- Bu migration: (1) izin listesindekiler dışındaki her security definer işlevden anon ve PUBLIC EXECUTE'u kaldırır (authenticated'ın yetkisi aynen
-- kalır: RLS ve depolama politikaları işlevleri bu rolle çağırır), (2) yeni işlevlerde varsayılan yetkiyi aynı yönde değiştirir,
-- (3) search_path'i sabit olmayan yardımcı işlevlere sabit bir yol verir. Yeniden çalıştırılabilir.
-- İzin listesi tests/qa-db.spec.mjs içinde de tutulur; yeni bir herkese açık işlev eklemek bilinçli bir karar olmalıdır.

-- ---------------------------------------------------------------------
-- 1. Mevcut işlevler
--    İzin listesi (oturumsuz kullanılabilen): invite_preview (davet sayfası), signup_code_ok (kayıt formu), site_invite_info (site davet sayfası),
--    submit_lead (web kurumsal başvuru), report_error (oturum öncesi hata kaydı), verify_rent_certificate (kira belgesi doğrulama).
-- ---------------------------------------------------------------------
do $$
declare
  f record;
  keep constant text[] := array['invite_preview', 'signup_code_ok', 'site_invite_info', 'submit_lead', 'report_error', 'verify_rent_certificate'];
  had_auth boolean;
  had_svc boolean;
  has_svc boolean := exists (select 1 from pg_roles where rolname = 'service_role');
begin
  for f in
    select p.oid, p.oid::regprocedure as sig
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f' and p.prosecdef and p.proname <> all (keep)
       and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')   -- eklentiye ait işlevlere dokunma
  loop
    had_auth := has_function_privilege('authenticated', f.oid, 'execute');
    had_svc := has_svc and has_function_privilege('service_role', f.oid, 'execute');
    execute format('revoke execute on function %s from public, anon', f.sig);
    -- authenticated ve service_role yetkiyi yalnız PUBLIC üzerinden alıyorsa (Supabase'de doğrudan alırlar; yerel testte almazlar) geri ver.
    if had_auth and not has_function_privilege('authenticated', f.oid, 'execute') then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
    if had_svc and not has_function_privilege('service_role', f.oid, 'execute') then
      execute format('grant execute on function %s to service_role', f.sig);
    end if;
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- 2. Yeni işlevler: anon ve PUBLIC varsayılan EXECUTE'u kaldırılır; authenticated (ve service_role, varsa) doğrudan alır.
--    Dahili (yalnız tetikleyici/zamanlanmış iş) işlevler yazılırken ayrıca "revoke ... from authenticated" yapılmalıdır.
--    Not: "in schema public" varsayılanı PUBLIC'in yerleşik varsayılan EXECUTE'unu kaldırmaz; bu yüzden şemasız satır da gerekir.
-- ---------------------------------------------------------------------
alter default privileges in schema public revoke execute on functions from anon;
alter default privileges revoke execute on functions from public;
alter default privileges in schema public grant execute on functions to authenticated;
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    alter default privileges in schema public grant execute on functions to service_role;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 3. search_path sabit olmayan işlevler (card_trial_from, charge_word, fmt_tl, legal_label, month_tr, org_module_list, org_perm_list, pay_ref,
--    plan_of, plan_units, product_units, project_stage_label, project_stage_tr, quotes_tenant_ok, recent_messages, sector_modules,
--    short_name, signup_code_required, storage_path, touch_updated_at, trial_days, welcome_since ve varsa benzerleri)
-- ---------------------------------------------------------------------
do $$
declare f record;
begin
  for f in
    select p.oid::regprocedure as sig
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
       and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%')
       and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
  loop
    execute format('alter function %s set search_path = public', f.sig);
  end loop;
end $$;

-- ===== migration: 20261113134445_davet_kodlari.sql =====
-- davet kodları (üretim öncesi güvenlik denetimi, 2026-11-13)
-- Sorunlar: kodlar kısaydı (mülk 8 onaltılık hane = 32 bit; kurum "K"+7, site sakini "S"+7 = 28 bit) ve denemeye sınır yoktu; oturumsuz üç işlev
-- (invite_preview, site_invite_info, signup_code_ok) kod avcılığına yarıyordu ve site_invite_info geçerli bir kod için sakinin adını, telefonunu ve
-- e-postasını veriyordu; kabul işlevleri ayırt edici hata iletileri döndürüyordu; davet kimin için olduğuna bağlı değildi; site sakininin davet kodu
-- kurumun salt okur rollerince de okunabiliyordu.
-- Bu migration:
--  1. Yeni kodlar ≥80 bit: mülk 16 karakter, kurum "K"+16, site sakini "S"+16 (Crockford base32, büyük harf). Eski kodlar süresi dolana (sakin kodları kabul edilene)
--     kadar geçerli kalır. Kabul işlevleri girdiyi normalleştirir (büyük harf; boşluk, tire ve işaret atılır; O→0, I ve L→1).
--  2. invite_attempts + invite_throttle(): kullanıcı başına ve istemci IP'si başına saatte en çok 10 başarısız deneme; sınır dolunca doğru kod bile reddedilir.
--  3. Başarısız her kabul / önizleme tek biçimde sonuçlanır: kabul işlevleri NULL döndürür (kod yok, kullanılmış, süresi dolmuş, başka e-postaya ait ya da
--     deneme sınırı: hepsi aynı), önizleme işlevleri NULL / false döner. Neden hata fırlatılmıyor: işlev hata verirse PostgREST işlemi geri alır ve
--     başarısız denemenin kaydı da silinirdi; sınır işlemez. Oturum yok / hesap askıda hataları ve "kendi davetini kullanamazsın" gibi kod doğrulandıktan
--     sonraki iletiler eskisi gibi hata olarak kalır.
--  4. E-posta bağlama: davetin e-postası doluysa yalnız o e-postalı hesap kabul edebilir.
--  5. site_invite_info yalnız maskeli ad döndürür (telefon ve e-posta yok); site_resident_code(p_resident) kodu yalnız "Malik ve kiracılar" yetkisine verir;
--     site_residents.code sütunu istemciden yazılamaz. (Okumanın kapatılması eski istemciyi bozacağı için sonraki PR'dadır:
--     specs/followup-migrations/.)
--  6. site_invite_mail: aynı kişiye e-posta 2 dakikada bir.
-- Yeniden çalıştırılabilir. Eski kodlar ve eski istemci: kod biçimi serbest, işlev imzaları aynı; istemcinin yapması gereken değişiklikler
-- tests/davet-kodlari.sql.spec.mjs içinde.

-- ---------------------------------------------------------------------
-- 1. Kod üretici ve normalleştirici
-- ---------------------------------------------------------------------
-- n karakterlik (5 bit/karakter) kod. Rastgelelik: gen_random_uuid() (kriptografik); sürüm ve varyant baytları atılır, kalan 14 bayt/uuid kullanılır.
create or replace function public.gen_invite_code(n integer default 16) returns text
language plpgsql volatile set search_path = public as $$
declare
  alphabet constant text := '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  raw bytea;
  bits text := '';
  res text := '';
  i int;
begin
  if n is null or n < 1 or n > 40 then raise exception 'Geçersiz kod uzunluğu' using errcode = '22023'; end if;
  while length(bits) < n * 5 loop
    raw := uuid_send(gen_random_uuid());
    for i in 0..15 loop
      continue when i in (6, 8);
      bits := bits || get_byte(raw, i)::bit(8)::text;
    end loop;
  end loop;
  for i in 0..n - 1 loop
    res := res || substr(alphabet, (substring(bits from i * 5 + 1 for 5)::bit(5)::int) + 1, 1);
  end loop;
  return res;
end $$;

create or replace function public.invite_norm(c text) returns text
language sql immutable set search_path = public as $$
  select translate(upper(left(regexp_replace(coalesce(c, ''), '[^0-9A-Za-z]', '', 'g'), 40)), 'OIL', '011')
$$;

alter table public.invites alter column code set default public.gen_invite_code(16);
alter table public.org_invites alter column code set default ('K' || public.gen_invite_code(16));
alter table public.site_residents alter column code set default ('S' || public.gen_invite_code(16));

-- Ad maskesi: her sözcüğün ilk harfi ve ***  ("Ayşe Yılmaz" → "A*** Y***").
create or replace function public.mask_name(n text) returns text
language sql immutable set search_path = public as $$
  select regexp_replace(btrim(coalesce(n, '')), '(\S)\S*', '\1***', 'g')
$$;

-- ---------------------------------------------------------------------
-- 2. Deneme kaydı ve sınır
-- ---------------------------------------------------------------------
create table if not exists public.invite_attempts (
  id      bigint generated always as identity primary key,
  at      timestamptz not null default now(),
  user_id uuid,
  ip      text
);
create index if not exists invite_attempts_user on public.invite_attempts (user_id, at) where user_id is not null;
create index if not exists invite_attempts_ip on public.invite_attempts (ip, at) where ip is not null;
alter table public.invite_attempts enable row level security;     -- politika yok: yalnız security definer işlevler (ve service_role) yazar/okur
revoke all on public.invite_attempts from anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then revoke all on public.invite_attempts from service_role; end if;
end $$;

-- İstemci IP'si. Cloudflare'in koyduğu cf-connecting-ip varsa o (istemci uyduramaz), yoksa x-forwarded-for'un ilk girdisi.
-- Oturum açan kullanıcı sayacı ayrıca tutulur; IP yoksa (ör. kayıt sırasında auth tetikleyicisi) yalnız kullanıcıya bakılır.
create or replace function public.client_ip() returns text
language plpgsql stable set search_path = public as $$
declare h jsonb; v text;
begin
  begin h := nullif(current_setting('request.headers', true), '')::jsonb; exception when others then h := null; end;
  if h is null then return null; end if;
  v := coalesce(nullif(btrim(h ->> 'cf-connecting-ip'), ''), nullif(btrim(split_part(coalesce(h ->> 'x-forwarded-for', ''), ',', 1)), ''));
  return left(v, 64);
end $$;

-- true: kullanıcı ya da IP son bir saatte 10 başarısız deneme yapmış.
create or replace function public.invite_throttle() returns boolean
language plpgsql stable security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_ip text := public.client_ip();
begin
  if v_uid is null and v_ip is null then return false; end if;
  return (v_uid is not null and (select count(*) from public.invite_attempts a where a.user_id = v_uid and a.at > now() - interval '1 hour') >= 10)
      or (v_ip is not null and (select count(*) from public.invite_attempts a where a.ip = v_ip and a.at > now() - interval '1 hour') >= 10);
end $$;

create or replace function public.invite_fail() returns void
language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_ip text := public.client_ip();
begin
  if v_uid is null and v_ip is null then return; end if;
  insert into public.invite_attempts (user_id, ip) values (v_uid, v_ip);
end $$;

revoke execute on function public.invite_throttle() from public, anon, authenticated;
revoke execute on function public.invite_fail() from public, anon, authenticated;
revoke execute on function public.client_ip() from public, anon, authenticated;
revoke execute on function public.invite_norm(text) from public, anon, authenticated;
revoke execute on function public.mask_name(text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 3. Kabul işlevleri
-- ---------------------------------------------------------------------
create or replace function public.accept_invite(invite_code text) returns text
language plpgsql security definer set search_path = public as $$
declare
  inv public.invites;
  me  public.profiles;
  pid text;
  c   text := public.invite_norm(invite_code);
  mail text;
begin
  select * into me from public.profiles where id = auth.uid();
  if me.id is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.is_banned() then raise exception 'Hesap askıya alındı' using errcode = '42501'; end if;
  if public.invite_throttle() then return null; end if;

  select lower(btrim(email::text)) into mail from auth.users where id = me.id;
  select * into inv from public.invites where code = c for update;
  -- Tek sonuç: kod yok, kullanılmış, süresi dolmuş, başka e-postaya bağlı ya da deneme sınırı → NULL (başarısızlık kaydedilir).
  if inv.code is null or inv.accepted_by is not null or inv.expires_at < now()
     or (btrim(inv.email) <> '' and lower(btrim(inv.email)) is distinct from mail) then
    perform public.invite_fail();
    return null;
  end if;

  if inv.role = 'tenant' then
    -- Aynı e-posta birden çok rol taşıyabilir: mülk sahibi ve ekip hesapları da başka bir mülkte kiracı olabilir.
    -- Kendi mülkünün kiracı davetini kullanamaz (kendi evinin kiracısı olamaz).
    if me.id = inv.created_by or exists (select 1 from public.properties where id = inv.property_id and owner_id = me.id) then
      raise exception 'Kendi davetini kullanamazsın' using errcode = '22023';
    end if;
    insert into public.memberships (property_id, user_id, role, display_name, phone, email)
    values (inv.property_id, me.id, 'tenant', coalesce(nullif(me.name, ''), inv.name), coalesce(nullif(me.phone, ''), inv.phone),
            coalesce((select email from auth.users where id = me.id), inv.email))
    on conflict (property_id, user_id) do nothing;
    insert into public.messages (id, property_id, from_role, by_user, body)
    values (gen_random_uuid()::text, inv.property_id, 'system', null, me.name || ' eve katıldı');
  else
    if me.role not in ('team','landlord') then raise exception 'Ekip davetleri ekip ya da mülk sahibi hesapları içindir' using errcode = '22023'; end if;
    if me.id = inv.created_by then raise exception 'Kendi davetini kullanamazsın' using errcode = '22023'; end if;
    insert into public.team_members (owner_id, member_id, role, scope) values (inv.created_by, me.id, inv.role, inv.scope)
    on conflict (owner_id, member_id) do update set role = excluded.role,
      scope = case when public.team_members.scope = 'portfolio' then 'portfolio' else excluded.scope end;
    for pid in select id from public.properties
               where owner_id = inv.created_by and (inv.scope = 'portfolio' or id = inv.property_id) loop
      insert into public.memberships (property_id, user_id, role, display_name, email)
      values (pid, me.id, inv.role, me.name, coalesce((select email from auth.users where id = me.id), ''))
      on conflict (property_id, user_id) do update set role = excluded.role where public.memberships.role <> 'landlord';
    end loop;
    perform public.log_activity(inv.property_id, 'team', 'join', me.id::text, jsonb_build_object('role', inv.role, 'scope', inv.scope), inv.created_by);
  end if;

  update public.invites set accepted_by = me.id, accepted_at = now() where code = inv.code;
  return inv.property_id;
end $$;

create or replace function public.accept_org_invite(invite_code text) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  inv public.org_invites;
  me uuid := auth.uid();
  c text := public.invite_norm(invite_code);
  mail text;
begin
  if me is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.is_banned() then raise exception 'Hesap askıya alındı' using errcode = '42501'; end if;
  if public.invite_throttle() then return null; end if;
  select lower(btrim(email::text)) into mail from auth.users where id = me;
  select * into inv from public.org_invites where code = c for update;
  if inv.code is null or (inv.accepted_by is not null and inv.accepted_by <> me) or inv.expires_at < now()
     or (btrim(inv.email) <> '' and lower(btrim(inv.email)) is distinct from mail) then
    perform public.invite_fail();
    return null;
  end if;
  if inv.master then
    update public.org_members set is_master = false where org_id = inv.org_id and is_master and user_id <> me;
    insert into public.org_members (org_id, user_id, role_id, is_master) values (inv.org_id, me, null, true)
    on conflict (org_id, user_id) do update set is_master = true, role_id = null;
  else
    insert into public.org_members (org_id, user_id, role_id) values (inv.org_id, me, inv.role_id)
    on conflict (org_id, user_id) do update set role_id = case when public.org_members.is_master then null else excluded.role_id end;
  end if;
  update public.org_invites set accepted_by = me, accepted_at = now() where code = inv.code;
  return inv.org_id;
end $$;

create or replace function public.accept_site_invite(invite_code text) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  r public.site_residents;
  c text := public.invite_norm(invite_code);
  mail text;
begin
  if auth.uid() is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.is_banned() then raise exception 'Hesap askıya alındı' using errcode = '42501'; end if;
  if public.invite_throttle() then return null; end if;
  select lower(btrim(email::text)) into mail from auth.users where id = auth.uid();
  select * into r from public.site_residents where code = c for update;
  if r.id is not null and r.user_id = auth.uid() then return r.unit_id; end if;            -- aynı hesap kodu yeniden kullanırsa işlem değişmez
  if r.id is null or r.user_id is not null or (btrim(r.email) <> '' and lower(btrim(r.email)) is distinct from mail) then
    perform public.invite_fail();
    return null;
  end if;
  update public.site_residents set user_id = auth.uid() where id = r.id;
  return r.unit_id;
end $$;

-- ---------------------------------------------------------------------
-- 4. Oturumsuz önizleme / kod denetimi (anon): geçerli koddan başka hiçbir şey döndürmez
-- ---------------------------------------------------------------------
create or replace function public.invite_preview(invite_code text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare r jsonb; c text := public.invite_norm(invite_code);
begin
  if public.invite_throttle() then return null; end if;
  select jsonb_build_object('role', i.role, 'scope', i.scope, 'owner', o.name, 'property', p.name, 'valid', true, 'email_bound', btrim(i.email) <> '')
    into r
    from public.invites i join public.properties p on p.id = i.property_id join public.profiles o on o.id = i.created_by
   where i.code = c and i.accepted_by is null and i.expires_at > now();
  if r is null then perform public.invite_fail(); end if;
  return r;
end $$;

create or replace function public.signup_code_ok(invite_code text) returns boolean
language plpgsql volatile security definer set search_path = public as $$
declare c text := public.invite_norm(invite_code); ok boolean;
begin
  if public.invite_throttle() then return false; end if;
  if length(c) not between 6 and 24 then
    if length(c) > 0 then perform public.invite_fail(); end if;
    return false;
  end if;
  ok := exists (select 1 from public.invites i where i.code = c and i.role = 'tenant' and i.accepted_by is null and i.expires_at > now())
     or exists (select 1 from public.site_residents r where r.code = c and r.user_id is null);
  if not ok then perform public.invite_fail(); end if;
  return ok;
end $$;

-- Site daveti önizlemesi: kurum, daire ve rol; ad yalnız maskeli, telefon/e-posta yok (e-postaya bağlı olup olmadığı bilgisi var).
create or replace function public.site_invite_info(invite_code text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare res jsonb; c text := public.invite_norm(invite_code);
begin
  if public.invite_throttle() then return null; end if;
  select jsonb_build_object('org', o.name, 'sector', o.sector, 'unit', public.unit_label(r.unit_id), 'role', r.role,
                            'name', public.mask_name(r.name), 'email_bound', btrim(r.email) <> '', 'used', false)
    into res
    from public.site_residents r join public.organizations o on o.id = r.org_id
   where r.code = c and r.user_id is null;
  if res is null then perform public.invite_fail(); end if;
  return res;
end $$;

-- ---------------------------------------------------------------------
-- 5. Sakin davet kodu: yalnız "Malik ve kiracılar" yetkisi okur
-- ---------------------------------------------------------------------
create or replace function public.site_resident_code(p_resident uuid) returns text
language plpgsql stable security definer set search_path = public as $$
declare r public.site_residents;
begin
  if auth.uid() is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  select * into r from public.site_residents where id = p_resident;
  if r.id is null then raise exception 'Kişi bulunamadı' using errcode = 'P0002'; end if;
  if not public.org_can(r.org_id, 'residents.manage') then raise exception 'Davet yetkin yok' using errcode = '42501'; end if;
  return r.code;
end $$;
grant execute on function public.site_resident_code(uuid) to authenticated;

-- Sütun yetkileri: code istemciden YAZILAMAZ (istemci kod uyduramaz). Eski istemci yalnız bu sütunları yazar (saveResident, markInvited, toplu ekleme),
-- bu yüzden yazma kısıtı eski istemciyi bozmaz; mailed_at ve code yalnız sunucuda yazılır.
-- Okuma kısıtı (code sütununu istemciden gizleyen "revoke select" ve sütun listesiyle "grant select") BU migrationda YOKTUR: yayındaki eski web istemcisi
-- "select *" ve "insert ... returning *" kullanır ve sütun yetkisiyle bozulur. O değişiklik, yeni site yayına çıkıp en az 24 saat geçtikten sonra ayrı bir PR'da
-- uygulanır: specs/followup-migrations/20261113141601_site_residents_kod_gizle.sql (README.md orada). Yeni istemci kodu zaten site_resident_code() ile okur.
alter table public.site_residents add column if not exists mailed_at timestamptz;
revoke insert, update on public.site_residents from authenticated;
grant insert (org_id, unit_id, user_id, role, name, phone, email, lives_here, invited_at) on public.site_residents to authenticated;
grant update (org_id, unit_id, user_id, role, name, phone, email, lives_here, invited_at) on public.site_residents to authenticated;

-- ---------------------------------------------------------------------
-- 6. Davet e-postası: aynı kişiye 2 dakikada bir (site-invite işlevi {throttled:true} alınca göndermez)
-- ---------------------------------------------------------------------
create or replace function public.site_invite_mail(rid uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r public.site_residents; o public.organizations;
begin
  select * into r from public.site_residents where id = rid;
  if r.id is null then raise exception 'Kişi bulunamadı' using errcode = 'P0002'; end if;
  if not public.org_can(r.org_id, 'residents.manage') then raise exception 'Davet yetkin yok' using errcode = '42501'; end if;
  if r.user_id is not null then raise exception 'Bu kişi zaten katıldı' using errcode = '22023'; end if;
  if r.email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'E-posta adresi yok' using errcode = '22023'; end if;
  if r.mailed_at is not null and r.mailed_at > now() - interval '2 minutes' then return jsonb_build_object('throttled', true); end if;
  select * into o from public.organizations where id = r.org_id;
  update public.site_residents set invited_at = now(), mailed_at = now() where id = rid;
  return jsonb_build_object('email', r.email, 'name', r.name, 'role', r.role, 'code', r.code, 'org', o.name, 'sector', o.sector,
    'unit', public.unit_label(r.unit_id), 'by', (select name from public.profiles where id = auth.uid()));
end $$;

-- ---------------------------------------------------------------------
-- 7. Temizlik: deneme kayıtları 2 gün tutulur (zamanlanmış prune_logs işi siler)
-- ---------------------------------------------------------------------
create or replace function public.prune_logs(days integer default 90) returns integer
language plpgsql security definer set search_path = public as $$
declare n int; m int;
begin
  delete from public.client_errors where at < now() - make_interval(days => greatest(days, 1));
  get diagnostics n = row_count;
  delete from public.function_logs where at < now() - make_interval(days => greatest(days, 1));
  get diagnostics m = row_count;
  delete from public.invite_attempts where at < now() - interval '2 days';
  return n + m;
end $$;

-- ===== migration: 20261113135200_depolama_sinirlari.sql =====
-- depolama sınırları (üretim öncesi güvenlik denetimi, 2026-11-13)
-- Sorunlar: (1) evim kovasında sunucu tarafı boyut ve tür sınırı yoktu (yalnız istemci denetliyordu); (2) site klasöründe (site-<kurum>/) sakin,
-- yönetimin yüklediği her dosyayı ve başka sakinlerin dekontlarını okuyabiliyordu; salt okur kurum rolleri yazabiliyordu; (3) kullanıcı başına kota yoktu;
-- (4) evim_read/_write/_delete politikaları klasör adını mülk kimliği sayıyordu: "site-<kurum>" ya da "hukuk-<kullanıcı>" adlı bir mülk açan kişi
-- o klasörün üyesi/sahibi olurdu (yetki_duzeltmeleri kimlik önekini yasakladı; bu politikalar da öneklere artık hiç eşleşmez).
-- Yeniden çalıştırılabilir. Kova ayarı yalnız storage.buckets'ta sütunlar varsa yazılır (yerel testlerdeki yalın şemada yok).

-- ---------------------------------------------------------------------
-- 1. Kova sınırları: dosya başına 10 MB; uygulamanın yüklediği türler (app-ui/media.ts, backend.js → extOf):
--    görseller (jpeg, png, webp; heic/heif telefon fotoğrafı yedeği), PDF, talep ekleri için videolar (mp4, m4v, mov, webm).
--    Genel (global) dosya sınırı Storage ayarlarında 10 MB'tan büyük olmalıdır (varsayılan 50 MB). Kova sınırı genel sınırdan küçük olmalıdır.
-- ---------------------------------------------------------------------
do $$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'storage' and table_name = 'buckets' and column_name = 'file_size_limit')
     and exists (select 1 from information_schema.columns where table_schema = 'storage' and table_name = 'buckets' and column_name = 'allowed_mime_types') then
    update storage.buckets
       set file_size_limit = 10485760,
           allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'image/heif', 'application/pdf',
                                      'video/mp4', 'video/x-m4v', 'video/quicktime', 'video/webm']
     where id = 'evim';
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 2. Mülk klasörleri: kimliği "site-" ya da "hukuk-" ile başlayan klasörler mülk sayılmaz
--    (üyelik/sahiplik denetimi bu öneklerde hiçbir zaman doğru dönmez; kendi yüklediğin dosyayı okuma ve yönetici okuması aynı kalır).
-- ---------------------------------------------------------------------
drop policy if exists evim_read on storage.objects;
create policy evim_read on storage.objects for select to authenticated
  using (bucket_id = 'evim' and (public.is_admin() or owner = (select auth.uid())
    or ((storage.foldername(name))[1] !~* '^(site|hukuk)-'
        and public.is_member((storage.foldername(name))[1])
        and public.file_review_ok(storage.objects.name))));

drop policy if exists evim_write on storage.objects;
create policy evim_write on storage.objects for insert to authenticated
  with check (bucket_id = 'evim' and (storage.foldername(name))[1] !~* '^(site|hukuk)-' and public.is_member((storage.foldername(name))[1]));

drop policy if exists evim_delete on storage.objects;
create policy evim_delete on storage.objects for delete to authenticated
  using (bucket_id = 'evim' and (storage.foldername(name))[1] !~* '^(site|hukuk)-'
         and public.is_owner((storage.foldername(name))[1]) and not public.file_in_locked_inspect(name));

-- ---------------------------------------------------------------------
-- 3. Site klasörü (site-<kurum>/<dosya>)
--    Okuma: kurum üyeleri klasörün tamamını (tablolardaki okuma kurallarıyla aynı); sakin yalnız kendi yüklediklerini (evim_read: sahibi) ve
--    kendisine görünen kayıtlara bağlı dosyaları: herkese açık / kendi dairesine açık belgeler, kendi dairesinin dekontları, proje belgeleri ve
--    fotoğrafları, kendi talebinin ekleri, yönetimin kendi talebine yazdığı ekler, paylaşıma açılmış gider belgeleri. Küçük kopya (".k") asıl dosyanın kuralına bağlıdır.
--    Yazma: yönetimde dosya yükleyen bir yetkiye (belge, tahakkuk, ödeme onayı, gider, proje, talep) sahip kişi ve siteye bağlı sakin;
--    tek seviyeli yol (site-<kurum>/<ad>); salt okur kurum rolleri yükleyemez.
-- ---------------------------------------------------------------------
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
                  and (d.audience = 'herkes' or (d.audience = 'daire' and public.site_linked(oid, d.unit_id))))
      or exists (select 1 from public.site_charges c where c.org_id = oid and c.receipt_path in (fname, base) and public.site_role(c.unit_id) is not null)
      or exists (select 1 from public.site_project_costs c where c.org_id = oid and c.file in (fname, base))
      or exists (select 1 from public.site_project_updates u where u.org_id = oid and (fname = any (u.photos) or base = any (u.photos)))
      or exists (select 1 from public.site_projects p where p.org_id = oid and p.cover in (fname, base) and not (p.kind <> 'proje' and p.status = 'acildi'))
      or exists (select 1 from public.site_requests r where r.org_id = oid and r.user_id = auth.uid() and (fname = any (r.media) or base = any (r.media)))
      or exists (select 1 from public.site_request_messages m join public.site_requests r on r.id = m.request_id
                  where m.org_id = oid and r.user_id = auth.uid() and (fname = any (m.media) or base = any (m.media)))
      or exists (select 1 from public.site_expenses e join public.site_cash c on c.org_id = e.org_id
                  where e.org_id = oid and e.receipt_path in (fname, base) and coalesce(c.share_summary, false) and coalesce(c.share_receipts, false));
end $$;

create or replace function public.site_file_write_ok(fname text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare oid uuid;
begin
  if auth.uid() is null or coalesce(fname, '') !~ '^site-[0-9a-f-]{36}/[^/]+$' then return false; end if;
  oid := substr(split_part(fname, '/', 1), 6)::uuid;
  return public.org_can(oid, 'documents.manage') or public.org_can(oid, 'charges.manage') or public.org_can(oid, 'payments.approve')
      or public.org_can(oid, 'expenses.manage') or public.org_can(oid, 'projects.manage') or public.org_can(oid, 'requests.manage')
      or public.is_site_resident(oid);
end $$;

drop policy if exists site_files_read on storage.objects;
create policy site_files_read on storage.objects for select to authenticated
  using (bucket_id = 'evim' and public.site_file_read_ok(name));
drop policy if exists site_files_write on storage.objects;
create policy site_files_write on storage.objects for insert to authenticated
  with check (bucket_id = 'evim' and public.site_file_write_ok(name));

-- ---------------------------------------------------------------------
-- 4. Kullanıcı başına kota: yüklediği (owner) dosyaların toplamı 1 GiB ya da 3000 dosya olunca yeni yükleme reddedilir.
--    Yumuşak sınırdır: denetim yükleme başlarken var olan toplam üzerinden yapılır (yeni dosyanın boyutu o an bilinmez); aşım en çok
--    eşzamanlı yükleme sayısı × 10 MB kadardır. storage.objects'ta tetikleyici kurulamaz (tablo supabase_storage_admin'in), bu yüzden politika.
--    Bedel: yükleme başına kullanıcının dosyaları üzerinde bir toplama (indeks yok; bugün 44 dosya).
-- ---------------------------------------------------------------------
create or replace function public.storage_quota_ok() returns boolean
language plpgsql stable security definer set search_path = public as $$
declare n int; used bigint;
begin
  if auth.uid() is null then return true; end if;
  select count(*), coalesce(sum(coalesce((to_jsonb(o) -> 'metadata' ->> 'size')::bigint, 0)), 0) into n, used
    from storage.objects o where o.bucket_id = 'evim' and o.owner = auth.uid();
  return n < 3000 and used < 1073741824;
end $$;

drop policy if exists evim_quota on storage.objects;
create policy evim_quota on storage.objects as restrictive for insert to authenticated
  with check (bucket_id <> 'evim' or public.storage_quota_ok());

-- ===== migration: 20261113135445_istek_sinirlari.sql =====
-- istek sınırları (üretim öncesi güvenlik denetimi, 2026-11-13)
-- Sorunlar: destek talebinde e-posta adresi istemciden geliyordu (lead-mail onay e-postası herhangi bir adrese gidebilirdi) ve günlük sınır yoktu;
-- submit_lead yalnız e-posta başına ve sistem geneli sınırlıydı (adresi değiştiren biri sistem sınırını doldururdu); report_error oturumsuzda yalnız
-- genel sınırı vardı; plan seçimi her farklı adet için e-posta üretirdi; push_subscriptions.endpoint her adresi kabul ediyordu (sunucu o adrese istek yapar: SSRF);
-- davet e-postasında kullanıcı başına günlük sınır yoktu; cihaz anahtarı başka kullanıcıya geçirilemiyordu (device_own politikası), çıkışta silinemiyordu.
-- Not: sınır sayaçları (request_log) yalnız başarıyla biten işlemde yazılır; hata fırlatan işlem geri alınır. Bu yüzden sayaç "başarılı kayıt" sayar (başvuru, hata
-- kaydı, e-posta); başarısız deneme sayaçları için bkz. invite_attempts (davet_kodlari).
-- Yeniden çalıştırılabilir.

-- ---------------------------------------------------------------------
-- 1. Ortak sayaç: request_log + rate_ok(tür, özne, sınır, süre)
-- ---------------------------------------------------------------------
create table if not exists public.request_log (
  id      bigint generated always as identity primary key,
  at      timestamptz not null default now(),
  kind    text not null,
  subject text not null
);
create index if not exists request_log_kind_subject on public.request_log (kind, subject, at);
alter table public.request_log enable row level security;          -- politika yok: yalnız security definer işlevler yazar/okur
revoke all on public.request_log from anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then revoke all on public.request_log from service_role; end if;
end $$;

-- true: sınır dolu değil, bir kayıt eklendi. false: son "süre" içinde zaten "sınır" kadar kayıt var (kayıt eklenmez).
create or replace function public.rate_ok(p_kind text, p_subject text, p_limit integer, p_window interval) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if p_subject is null then return true; end if;
  if (select count(*) from public.request_log r where r.kind = p_kind and r.subject = p_subject and r.at > now() - p_window) >= p_limit then return false; end if;
  insert into public.request_log (kind, subject) values (p_kind, p_subject);
  return true;
end $$;
revoke execute on function public.rate_ok(text, text, integer, interval) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 2. Destek talebi: e-posta hesabın e-postasına zorlanır; günde en çok 10
-- ---------------------------------------------------------------------
create or replace function public.guard_support_request() returns trigger
language plpgsql security definer set search_path = public as $$
declare em text;
begin
  -- Yalnız uygulamadan (source 'app') oturumla gelen satırlar; web başvurusu submit_lead ile gelir, sunucu yolları oturumsuzdur.
  if new.source = 'app' and auth.uid() is not null then
    if (select count(*) from public.support_requests s where s.user_id = auth.uid() and s.source = 'app' and s.created_at > now() - interval '1 day') >= 10 then
      raise exception 'Günlük başvuru sınırına ulaştın. Yarın yeniden dene.' using errcode = '54000';
    end if;
    select lower(btrim(u.email::text)) into em from auth.users u where u.id = auth.uid();
    new.email := coalesce(em, '');
  end if;
  return new;
end $$;
revoke execute on function public.guard_support_request() from public, anon, authenticated;
drop trigger if exists guard_support_request on public.support_requests;
create trigger guard_support_request before insert on public.support_requests for each row execute function public.guard_support_request();

drop policy if exists support_insert on public.support_requests;
create policy support_insert on public.support_requests for insert to authenticated
  with check (user_id = (select auth.uid()) and status = 'open' and source = 'app');

-- ---------------------------------------------------------------------
-- 3. Herkese açık başvuru ve hata kaydı: IP başına sınır
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.submit_lead(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  nm text := btrim(coalesce(p ->> 'name', ''));
  em text := lower(btrim(coalesce(p ->> 'email', '')));
  ph text := btrim(coalesce(p ->> 'phone', ''));
  co text := btrim(coalesce(p ->> 'company', ''));
  msg text := btrim(coalesce(p ->> 'message', ''));
  units int;
  types jsonb := coalesce(p -> 'types', '[]'::jsonb);
  rid uuid;
begin
  if length(nm) not between 2 and 120 then raise exception 'Adını yaz.' using errcode = '22023'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(em) > 200 then raise exception 'Geçerli bir e-posta adresi yaz.' using errcode = '22023'; end if;
  if length(ph) > 30 or length(co) > 160 or length(msg) > 4000 then raise exception 'Alanlardan biri çok uzun.' using errcode = '22023'; end if;
  if coalesce((p ->> 'consent')::boolean, false) is not true then raise exception 'Aydınlatma metnini onayla.' using errcode = '22023'; end if;
  begin units := nullif(p ->> 'units', '')::int; exception when others then units := null; end;
  if units is not null and (units < 0 or units > 1000000) then units := null; end if;
  if jsonb_typeof(types) <> 'array' or exists (select 1 from jsonb_array_elements_text(types) x where x not in ('Konut','Ofis','Mağaza','Depo','Arsa','Diğer')) then
    types := '[]'::jsonb;
  end if;
  -- Kötüye kullanım sınırı: aynı adresten saatte en fazla 3, sistem genelinde 10 dakikada en fazla 30 başvuru.
  if (select count(*) from public.support_requests where source = 'web' and email = em and created_at > now() - interval '1 hour') >= 3
     or (select count(*) from public.support_requests where source = 'web' and created_at > now() - interval '10 minutes') >= 30 then
    raise exception 'Çok sık başvuru. Biraz sonra yeniden dene.' using errcode = '54000';
  end if;
  -- İstemci IP'si başına saatte en çok 5 başvuru (e-posta adresini değiştirerek yapılan toplu gönderimi keser). IP bilinmiyorsa yalnız yukarıdaki sınırlar.
  if public.client_ip() is not null and not public.rate_ok('lead', public.client_ip(), 5, interval '1 hour') then
    raise exception 'Çok sık başvuru. Biraz sonra yeniden dene.' using errcode = '54000';
  end if;
  insert into public.support_requests (user_id, kind, units, name, email, phone, message, company, source, details)
  values (auth.uid(), 'kurumsal', units, nm, em, ph, msg, co, 'web', jsonb_build_object(
    'types', types,
    'role', left(coalesce(p ->> 'role', ''), 60),
    'city', left(coalesce(p ->> 'city', ''), 80),
    'timeline', left(coalesce(p ->> 'timeline', ''), 60)))
  returning id into rid;
  return rid;
end $function$;

CREATE OR REPLACE FUNCTION public.report_error(p jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare uid uuid := auth.uid(); v_ip text := public.client_ip();
begin
  if uid is not null and (select count(*) from public.client_errors where user_id = uid and at > now() - interval '1 hour') >= 30 then return; end if;
  if uid is null and (select count(*) from public.client_errors where user_id is null and at > now() - interval '1 hour') >= 500 then return; end if;
  -- Oturumsuz kayıtta IP başına saatte en çok 60 (yalnız kaydedilen hata sayılır; sınır aşılınca kayıt sessizce atlanır).
  if uid is null and v_ip is not null and not public.rate_ok('error', v_ip, 60, interval '1 hour') then return; end if;
  insert into public.client_errors (user_id, route, message, stack, kind, platform, version, agent)
  values (uid, left(coalesce(p->>'route', ''), 200), left(coalesce(p->>'message', ''), 1000), left(coalesce(p->>'stack', ''), 4000),
          case when p->>'kind' in ('error','rejection','render','caught') then p->>'kind' else 'error' end,
          left(coalesce(p->>'platform', ''), 20), left(coalesce(p->>'version', ''), 40), left(coalesce(p->>'agent', ''), 300));
end $function$;

-- ---------------------------------------------------------------------
-- 4. Plan seçimi e-postası ve davet e-postası: kullanıcı başına günlük sınır
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.queue_plan_choice()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c jsonb := new.settings -> 'planChoice'; o jsonb := old.settings -> 'planChoice'; mail text; yr boolean;
begin
  if new.role <> 'landlord' or c is null or jsonb_typeof(c) <> 'object' or c ->> 'plan' not in ('tek', 'bes') then return new; end if;
  yr := (c ->> 'yearly') = 'true';
  if o is not null and jsonb_typeof(o) = 'object'
     and (o ->> 'plan', o ->> 'units', coalesce(o ->> 'yearly', 'false')) is not distinct from (c ->> 'plan', c ->> 'units', coalesce(c ->> 'yearly', 'false')) then
    return new;
  end if;
  -- Kullanıcı başına günde en çok 5 plan seçimi e-postası (her farklı mülk adedi ayrı e-posta üretirdi).
  if (select count(*) from public.mail_outbox where kind = 'plan_choice' and data ->> 'user' = new.id::text and created_at > now() - interval '1 day') >= 5 then
    return new;
  end if;
  select email::text into mail from auth.users where id = new.id;
  insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
  values ('plan_choice', null, 'tr',
          jsonb_build_object('user', new.id, 'name', coalesce(new.name, ''), 'email', coalesce(mail, ''), 'plan', c ->> 'plan',
                             'units', left(coalesce(c ->> 'units', ''), 6), 'yearly', yr),
          new.id::text || ':' || (c ->> 'plan') || ':' || coalesce(c ->> 'units', '') || ':' || yr::text || ':' || to_char(now(), 'YYYYMMDD'))
  on conflict do nothing;
  return new;
exception when others then
  return new;
end $function$;

CREATE OR REPLACE FUNCTION public.invite_mail_claim(uid uuid, invite_code text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare i public.invites; o public.profiles; pname text;
begin
  select * into i from public.invites where code = upper(trim(invite_code)) and created_by = uid for update;
  if not found or i.accepted_by is not null or i.expires_at <= now() or btrim(i.email) = '' or i.role <> 'tenant' then return null; end if;
  if i.mailed_at is not null and i.mailed_at > now() - interval '2 minutes' then return jsonb_build_object('throttled', true); end if;
  -- Mülk sahibi başına günde en çok 40 davet e-postası (e-posta kutusunu ve gönderici itibarını korur).
  if not public.rate_ok('invite_mail', uid::text, 40, interval '1 day') then return jsonb_build_object('throttled', true); end if;
  update public.invites set mailed_at = now() where code = i.code;
  select * into o from public.profiles where id = uid;
  select name into pname from public.properties where id = i.property_id;
  return jsonb_build_object('code', i.code, 'email', i.email, 'name', i.name, 'owner', coalesce(o.name, ''),
                            'property', coalesce(pname, ''), 'lang', coalesce(o.lang, 'tr'), 'expires', i.expires_at);
end $function$;

-- ---------------------------------------------------------------------
-- 5. Web push uç noktası: yalnız bilinen itme servislerinin https adresleri (sunucu bu adrese istek yapar).
--    Mevcut satırlar kontrol edilmez (NOT VALID); satır yoksa ya da hepsi uyuyorsa kural doğrulanır.
-- ---------------------------------------------------------------------
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'push_subscriptions_endpoint_host' and conrelid = 'public.push_subscriptions'::regclass) then
    alter table public.push_subscriptions add constraint push_subscriptions_endpoint_host check (
      length(endpoint) <= 2000
      and endpoint ~* '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|([a-z0-9-]+\.)*push\.apple\.com|([a-z0-9-]+\.)*notify\.windows\.com)(:443)?/'
    ) not valid;
  end if;
  if not exists (select 1 from public.push_subscriptions
                  where not (length(endpoint) <= 2000 and endpoint ~* '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|([a-z0-9-]+\.)*push\.apple\.com|([a-z0-9-]+\.)*notify\.windows\.com)(:443)?/')) then
    alter table public.push_subscriptions validate constraint push_subscriptions_endpoint_host;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 6. Cihaz anahtarı (native push): kaydet / sil işlevleri
--    register: anahtarı çağıran kullanıcıya bağlar (paylaşılan cihazda önceki kullanıcıdan devralır); kullanıcı başına en çok 20 anahtar.
--    unregister: çağıranın anahtarını siler; sahibinin açık oturumu kalmamış (yetim) anahtar da silinir (çıkış sonrası yeniden başlatılan cihaz).
-- ---------------------------------------------------------------------
create or replace function public.register_device_token(p_token text, p_platform text) returns void
language plpgsql security definer set search_path = public as $$
declare t text := btrim(coalesce(p_token, ''));
begin
  if auth.uid() is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if p_platform is null or p_platform not in ('ios', 'android') then raise exception 'Geçersiz platform' using errcode = '22023'; end if;
  if length(t) < 8 or length(t) > 4096 then raise exception 'Geçersiz cihaz anahtarı' using errcode = '22023'; end if;
  insert into public.device_tokens (token, user_id, platform) values (t, auth.uid(), p_platform)
  on conflict (token) do update set user_id = auth.uid(), platform = excluded.platform, created_at = now();
  delete from public.device_tokens d where d.user_id = auth.uid()
     and d.token not in (select x.token from public.device_tokens x where x.user_id = auth.uid() order by x.created_at desc, x.token limit 20);
end $$;

create or replace function public.unregister_device_token(p_token text) returns void
language plpgsql security definer set search_path = public as $$
declare t text := btrim(coalesce(p_token, ''));
begin
  if auth.uid() is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  delete from public.device_tokens d where d.token = t
     and (d.user_id = auth.uid() or not exists (select 1 from auth.sessions s where s.user_id = d.user_id));
end $$;
grant execute on function public.register_device_token(text, text) to authenticated;
grant execute on function public.unregister_device_token(text) to authenticated;

-- ---------------------------------------------------------------------
-- 7. Temizlik: sayaç kayıtları 2 gün tutulur (zamanlanmış prune_logs işi siler)
-- ---------------------------------------------------------------------
create or replace function public.prune_logs(days integer default 90) returns integer
language plpgsql security definer set search_path = public as $$
declare n int; m int;
begin
  delete from public.client_errors where at < now() - make_interval(days => greatest(days, 1));
  get diagnostics n = row_count;
  delete from public.function_logs where at < now() - make_interval(days => greatest(days, 1));
  get diagnostics m = row_count;
  delete from public.invite_attempts where at < now() - interval '2 days';
  delete from public.request_log where at < now() - interval '2 days';
  return n + m;
end $$;

-- ===== migration: 20261113135644_kasa_sirlari.sql =====
-- kasa sırları (üretim öncesi güvenlik denetimi, 2026-11-13)
-- Sorun: 4 webhook tetikleyicisi (support_requests.talep, legal_requests.hukuki → lead-mail; notifications.bildirim → push; mail_outbox.kuyruk → mail-send) ve
-- 4 HTTP zamanlanmış iş (anahtar-mail-sweep, anahtar-rapor-aylik, anahtar-rapor-yillik, tufe-sync-aylik) gizli anahtarları (bir tanesi info@anahtar.io
-- posta kutusunun parolasıyla aynıydı) ve service_role JWT'sini düz metin olarak tetikleyici/iş tanımında taşıyordu: tanımı okuyabilen herkes (pg_dump,
-- yedek, yönetim paneli, bu repo) anahtarları görürdü. Hedef işlevlerin hepsi verify_jwt=false'tur; Authorization başlığı gereksizdi.
-- Çözüm: gizli değerler Supabase Vault'ta durur, başlıklar ÇAĞRI ANINDA oluşturulur; tetikleyici ve iş tanımlarında hiçbir gizli değer yoktur.
-- Bu dosyaya hiçbir gizli değer yazılmaz; yalnız Vault'taki kayıtların ADLARI geçer.
--
-- Vault'ta bulunması gereken kayıtlar (SQL Editor: select vault.create_secret('<değer>', '<ad>', '<açıklama>'); değerler git'e, sohbete, yoruma yazılmaz):
--   anahtar_functions_url   fonksiyonların taban adresi, ör. https://<proje>.supabase.co/functions/v1   (gizli değil; ayar olarak tutulur)
--   anahtar_lead_secret     lead-mail    → başlık x-anahtar-secret  (işlev ortam değişkeni LEAD_SECRET)
--   anahtar_mail_secret     mail-send    → başlık x-anahtar-secret  (MAIL_SECRET)
--   anahtar_push_secret     push         → başlık x-evim-secret     (WEBHOOK_SECRET)
--   anahtar_report_secret   report       → başlık x-anahtar-secret  (REPORT_SECRET)
--   anahtar_tufe_secret     tufe-sync    → başlık x-anahtar-secret  (TUFE_SECRET)
--   anahtar_billing_secret  billing      → başlık x-anahtar-secret  (BILLING_CRON_SECRET)
-- Her gizli değer ayrı, rastgele ve en az 32 bayttır. Vault, pg_net ve pg_cron eklentileri kuruluysa kayıtların hepsi bulunmalıdır; biri eksikse bu migration
-- hiçbir şeyi değiştirmeden hata verir. Eklentiler yoksa (yerel test, staging) bu dosyadaki kurulum atlanır; yardımcı işlevler yine oluşturulur.
-- Yeniden çalıştırılabilir (tetikleyiciler yeniden kurulur, işler adıyla silinip yeniden zamanlanır).

-- ---------------------------------------------------------------------
-- 0. Ön denetim: gerekli Vault kayıtları var mı? (hiçbir şey değişmeden önce)
-- ---------------------------------------------------------------------
do $$
declare
  has_vault boolean := to_regclass('vault.decrypted_secrets') is not null;
  has_net   boolean := exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'net' and p.proname = 'http_post');
  has_cron  boolean := to_regclass('cron.job') is not null;
  need text[];
  missing text;
begin
  if not (has_vault and has_net) then
    raise notice 'kasa_sirlari: Vault ya da pg_net yok; webhook ve zamanlanmış iş kurulumu atlandı';
    return;
  end if;
  need := array['anahtar_functions_url', 'anahtar_lead_secret', 'anahtar_mail_secret', 'anahtar_push_secret'];
  if has_cron then need := need || array['anahtar_report_secret', 'anahtar_tufe_secret', 'anahtar_billing_secret']; end if;
  execute 'select string_agg(n, '', '' order by n) from unnest($1::text[]) n
            where not exists (select 1 from vault.decrypted_secrets s where s.name = n and btrim(coalesce(s.decrypted_secret, '''')) <> '''')'
    into missing using need;
  if missing is not null then
    raise exception 'Vault gizli anahtarı eksik: %. Önce SQL Editor''de vault.create_secret(değer, ad) ile ekle (değerleri git''e yazma); sonra bu migration''ı yeniden uygula.', missing
      using errcode = '55000';
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 1. Yardımcı işlevler (eklentiler olmasa da oluşturulur; yalnız çalıştırıldıklarında Vault/pg_net gerekir)
-- ---------------------------------------------------------------------
-- Vault'tan bir kayıt (yalnız bu işlevler okur; istemciye kapalı).
create or replace function public.anahtar_secret(p_name text) returns text
language plpgsql stable security definer set search_path = public as $$
declare v text;
begin
  execute 'select decrypted_secret from vault.decrypted_secrets where name = $1' into v using p_name;
  return v;
end $$;

-- Bir edge işlevini çağırır: adres ve gizli başlık değeri ÇAĞRI ANINDA Vault'tan okunur; Authorization başlığı yoktur.
-- p_fn: işlev adı (lead-mail, push, ...), p_secret: Vault kayıt adı, p_header: gizli başlığın adı, p_timeout: yanıt bekleme (ms).
create or replace function public.anahtar_call(p_fn text, p_secret text, p_header text, p_body jsonb default '{}'::jsonb, p_timeout integer default 10000) returns bigint
language plpgsql security definer set search_path = public as $$
declare base text := btrim(coalesce(public.anahtar_secret('anahtar_functions_url'), '')); sec text := public.anahtar_secret(p_secret); rid bigint;
begin
  if base !~ '^https://' then raise exception 'anahtar_functions_url geçersiz (https ile başlamalı)' using errcode = '55000'; end if;
  if sec is null or btrim(sec) = '' then raise exception 'Vault kaydı eksik: %', p_secret using errcode = '55000'; end if;
  execute 'select net.http_post(url := $1, body := $2, headers := $3, timeout_milliseconds := $4)'
    into rid using rtrim(base, '/') || '/' || p_fn, coalesce(p_body, '{}'::jsonb),
      jsonb_build_object('Content-Type', 'application/json', p_header, sec), greatest(p_timeout, 1000);
  return rid;
end $$;

-- Webhook tetikleyicisi: supabase_functions.http_request ile aynı yük ({type, table, schema, record, old_record}); bağımsız değişkenler:
-- işlev adı, Vault kayıt adı, gizli başlığın adı. Hata ana işlemi bozmaz (başvuru/bildirim yine kaydedilir); uyarı günlüğe düşer, değer yazılmaz.
create or replace function public.anahtar_webhook() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  begin
    perform public.anahtar_call(tg_argv[0], tg_argv[1], tg_argv[2],
      jsonb_build_object('type', tg_op, 'table', tg_table_name, 'schema', tg_table_schema,
        'record', case when tg_op = 'DELETE' then null else to_jsonb(new) end,
        'old_record', case when tg_op = 'INSERT' then null else to_jsonb(old) end), 10000);
  exception when others then
    raise warning 'anahtar_webhook % -> %: % (%)', tg_table_name, tg_argv[0], sqlerrm, sqlstate;
  end;
  return case when tg_op = 'DELETE' then old else new end;
end $$;

revoke execute on function public.anahtar_secret(text) from public, anon, authenticated;
revoke execute on function public.anahtar_call(text, text, text, jsonb, integer) from public, anon, authenticated;
revoke execute on function public.anahtar_webhook() from public, anon, authenticated;
-- Supabase service_role'e yeni işlevlerde varsayılan olarak EXECUTE verir; gizli değerleri okuyan işlevlere service_role (edge işlevleri) de erişmemeli.
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    revoke execute on function public.anahtar_secret(text) from service_role;
    revoke execute on function public.anahtar_call(text, text, text, jsonb, integer) from service_role;
    revoke execute on function public.anahtar_webhook() from service_role;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- 2. Webhook tetikleyicileri (eskileri supabase_functions.http_request ile düz metin başlık taşıyordu)
-- ---------------------------------------------------------------------
do $$
begin
  if to_regclass('vault.decrypted_secrets') is null
     or not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'net' and p.proname = 'http_post') then
    return;
  end if;
  drop trigger if exists talep on public.support_requests;
  create trigger talep after insert on public.support_requests
    for each row execute function public.anahtar_webhook('lead-mail', 'anahtar_lead_secret', 'x-anahtar-secret');
  drop trigger if exists hukuki on public.legal_requests;
  create trigger hukuki after insert on public.legal_requests
    for each row execute function public.anahtar_webhook('lead-mail', 'anahtar_lead_secret', 'x-anahtar-secret');
  drop trigger if exists bildirim on public.notifications;
  create trigger bildirim after insert on public.notifications
    for each row execute function public.anahtar_webhook('push', 'anahtar_push_secret', 'x-evim-secret');
  drop trigger if exists kuyruk on public.mail_outbox;
  create trigger kuyruk after insert on public.mail_outbox
    for each row execute function public.anahtar_webhook('mail-send', 'anahtar_mail_secret', 'x-anahtar-secret');
end $$;

-- ---------------------------------------------------------------------
-- 3. Zamanlanmış işler (pg_cron): komutlarda gizli değer yok; başlık anahtar_call içinde çağrı anında oluşur
--    anahtar-mail-sweep     her 15 dakikada      mail-send   {"sweep":true}
--    anahtar-rapor-aylik    ayın 1'i 06:00 UTC   report      {"period":"month"}   (yanıt 120 sn beklenir)
--    anahtar-rapor-yillik   1 Ocak 06:30 UTC     report      {"period":"year"}
--    tufe-sync-aylik        her gün 13:00 UTC    tufe-sync   {}                   (30 sn)
--    anahtar-billing-reconcile  her gün 04:30 UTC  billing   {"action":"reconcile"}  (kaçan mağaza bildirimlerini yeniden eşitler)
--    anahtar-cron-prune     her gün 00:20 UTC    cron.job_run_details 14 günden eski kayıtları siler
-- ---------------------------------------------------------------------
do $$
declare j record;
begin
  if to_regclass('vault.decrypted_secrets') is null or to_regclass('cron.job') is null
     or not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'net' and p.proname = 'http_post') then
    return;
  end if;
  for j in select * from (values
    ('anahtar-mail-sweep', '*/15 * * * *',
      $c$select public.anahtar_call('mail-send', 'anahtar_mail_secret', 'x-anahtar-secret', '{"sweep":true}'::jsonb, 10000)$c$),
    ('anahtar-rapor-aylik', '0 6 1 * *',
      $c$select public.anahtar_call('report', 'anahtar_report_secret', 'x-anahtar-secret', '{"period":"month"}'::jsonb, 120000)$c$),
    ('anahtar-rapor-yillik', '30 6 1 1 *',
      $c$select public.anahtar_call('report', 'anahtar_report_secret', 'x-anahtar-secret', '{"period":"year"}'::jsonb, 120000)$c$),
    ('tufe-sync-aylik', '0 13 * * *',
      $c$select public.anahtar_call('tufe-sync', 'anahtar_tufe_secret', 'x-anahtar-secret', '{}'::jsonb, 30000)$c$),
    ('anahtar-billing-reconcile', '30 4 * * *',
      $c$select public.anahtar_call('billing', 'anahtar_billing_secret', 'x-anahtar-secret', '{"action":"reconcile"}'::jsonb, 30000)$c$),
    ('anahtar-cron-prune', '20 0 * * *',
      $c$delete from cron.job_run_details where end_time < now() - interval '14 days'$c$)
  ) as t(name, schedule, command) loop
    perform cron.unschedule(jobid) from cron.job where jobname = j.name;
    perform cron.schedule(j.name, j.schedule, j.command);
  end loop;
end $$;

-- ===== migration: 20261113140004_abonelik_magaza.sql =====
-- abonelik ve mağaza (üretim öncesi güvenlik denetimi ve mağaza hazırlığı, 2026-11-13)
-- 1. app_config: uygulamanın okuduğu, yöneticinin değiştirdiği ayarlar. "billing_paused" (ödeme duraklatma bayrağı) şimdiye dek uygulamada sabitti
--    (config.js billing.paused = true); mağazalar onaylayınca veritabanından açılır. Mevcut davranış değişmez: bayrak doğru (true) ile başlar.
-- 2. Mağaza test (sandbox) satın alımları erişim verir (access_state aynen sayar) ama gelir ve KPI hesaplarına (admin_kpis) ile abonelik
--    hatırlatmasına (billing_reminders) girmez.
-- 3. billing_reconcile_candidates(): günlük uzlaştırma işi (billing işlevi, service_role) için, süresi 2 gün içinde dolacak ya da son 30 günde dolmuş
--    mağaza abonelikleri.
-- 4. subscriptions yedek koruma: service_role (mağaza eşitlemesi) yöneticinin verdiği ya da promosyon olarak verilmiş ve süresi dolmamış paketi ezemez
--    (billing işlevi de bu satırları atlar; bu ikinci kattır). Süresi dolmuş hibe eşitlemeyle değiştirilebilir.
-- Yeniden çalıştırılabilir.

-- ---------------------------------------------------------------------
-- 1. app_config
-- ---------------------------------------------------------------------
create table if not exists public.app_config (
  key        text primary key check (key ~ '^[a-z][a-z0-9_]{0,63}$'),
  value      jsonb not null,
  updated_at timestamptz not null default now()
);
alter table public.app_config enable row level security;
drop policy if exists app_config_read on public.app_config;
create policy app_config_read on public.app_config for select to anon, authenticated using (true);
drop policy if exists app_config_admin on public.app_config;
create policy app_config_admin on public.app_config for all to authenticated
  using ((select public.is_admin())) with check ((select public.is_admin()));
revoke all on public.app_config from anon, authenticated;
grant select on public.app_config to anon, authenticated;
grant insert, update, delete on public.app_config to authenticated;     -- yazma yalnız yönetici politikasından geçer
insert into public.app_config (key, value) values ('billing_paused', 'true'::jsonb) on conflict (key) do nothing;

drop trigger if exists touch_app_config on public.app_config;
create trigger touch_app_config before update on public.app_config for each row execute function public.touch_updated_at();

-- Yöneticinin ayar değişikliği işlem kaydına yazılır (ödeme duraklatma bayrağı önemlidir).
create or replace function public.app_config_audit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.audit('config.set', new.key, jsonb_build_object('value', new.value));
  return new;
end $$;
revoke execute on function public.app_config_audit() from public, anon, authenticated;
drop trigger if exists app_config_audit on public.app_config;
create trigger app_config_audit after insert or update on public.app_config for each row
  when (auth.uid() is not null) execute function public.app_config_audit();

-- ---------------------------------------------------------------------
-- 2. Sandbox satın alımları gelir/KPI dışında
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_kpis(days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  d int := least(greatest(days, 1), 365);
  res jsonb;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  with owners as (
    -- Mağaza test (sandbox) satın alımları erişim verir (access_state) ama ödeyen/gelir sayımına girmez: o hesaplar "abone değil" sayılır.
    select p.id,
           case when exists (select 1 from public.subscriptions sx where sx.user_id = p.id and sx.environment = 'sandbox')
                then public.access_state(p.id) || jsonb_build_object('subscribed', false, 'plan', null)
                else public.access_state(p.id) end a,
           exists (select 1 from public.activity x where x.actor = p.id and x.at > now() - interval '30 days') active
    from public.profiles p where p.role = 'landlord'
  )
  select jsonb_build_object(
    'days', d,
    'users', (select jsonb_build_object('total', count(*), 'landlords', count(*) filter (where role = 'landlord'),
                                        'tenants', count(*) filter (where role = 'tenant'), 'team', count(*) filter (where role = 'team'))
              from public.profiles),
    'signups', jsonb_build_object(
       'period', (select count(*) from public.profiles where created_at > now() - make_interval(0, 0, 0, d)),
       'prev', (select count(*) from public.profiles where created_at <= now() - make_interval(0, 0, 0, d)
                                                       and created_at > now() - make_interval(0, 0, 0, 2 * d))),
    'owners', (select jsonb_build_object('total', count(*),
                 'paying', count(*) filter (where (a ->> 'subscribed')::boolean),
                 'trial', count(*) filter (where (a ->> 'inTrial')::boolean),
                 'expiring', count(*) filter (where (a ->> 'inTrial')::boolean and (a ->> 'trialEnds')::timestamptz < now() + interval '7 days'),
                 'active', count(*) filter (where active),
                 'lapsed', count(*) filter (where not (a ->> 'access')::boolean)) from owners),
    'plans', (select coalesce(jsonb_object_agg(plan, n), '{}'::jsonb) from
               (select a ->> 'plan' plan, count(*) n from owners where (a ->> 'subscribed')::boolean group by 1) x),
    'billingIssues', (select count(*) from public.subscriptions where billing_issue and coalesce(environment, '') <> 'sandbox'),
    'cancelling', (select count(*) from public.subscriptions where active and not will_renew and store <> 'admin' and coalesce(environment, '') <> 'sandbox'),
    'units', jsonb_build_object('total', (select count(*) from public.properties),
                                'connected', (select count(distinct property_id) from public.memberships where role = 'tenant')),
    'rent', jsonb_build_object(
       'month', (select coalesce(sum(amount), 0) from public.payments where kind = 'kira' and status in ('approved','partial') and month = to_char(now(), 'YYYY-MM')),
       'prevMonth', (select coalesce(sum(amount), 0) from public.payments where kind = 'kira' and status in ('approved','partial') and month = to_char(now() - interval '1 month', 'YYYY-MM'))),
    'supportOpen', (select count(*) from public.support_requests where status = 'open'),
    -- Aktivasyon hunisi: mülk sahibi → mülk ekledi → kiracı bağlandı → onaylı ödeme aldı.
    'funnel', (select jsonb_build_object(
       'owners', count(*),
       'withProperty', count(*) filter (where exists (select 1 from public.properties pr where pr.owner_id = o.id)),
       'withTenant', count(*) filter (where exists (select 1 from public.properties pr join public.memberships m on m.property_id = pr.id
                                                     where pr.owner_id = o.id and m.role = 'tenant')),
       'withPayment', count(*) filter (where exists (select 1 from public.properties pr join public.payments pa on pa.property_id = pr.id
                                                      where pr.owner_id = o.id and pa.status in ('approved','partial'))))
       from public.profiles o where o.role = 'landlord'),
    -- Etkin kullanıcı: son 7 / 30 günde en az bir işlem yapan (mülk sahibi, kiracı, ekip).
    'activeUsers', jsonb_build_object(
       'week', (select count(distinct actor) from public.activity where at > now() - interval '7 days'),
       'month', (select count(distinct actor) from public.activity where at > now() - interval '30 days')),
    -- Kiracı davetleri: dönemde oluşturulan ve kabul edilen.
    'invites', jsonb_build_object(
       'created', (select count(*) from public.invites where role = 'tenant' and created_at > now() - make_interval(0, 0, 0, d)),
       'accepted', (select count(*) from public.invites where role = 'tenant' and accepted_at > now() - make_interval(0, 0, 0, d))),
    -- Arıza / tadilat talepleri.
    'requests', jsonb_build_object(
       'open', (select count(*) from public.requests where status < 3),
       'done', (select count(*) from public.requests where status = 3),
       'period', (select count(*) from public.requests where req_date > current_date - d)),
    -- Geçen ayın ödemeleri: vadesinde (ödeme günü ≤ vade günü) ya da geç.
    'punctuality', (select jsonb_build_object(
       'onTime', count(*) filter (where pa.paid_on <= make_date(split_part(pa.month, '-', 1)::int, split_part(pa.month, '-', 2)::int, least(greatest(pr.due_day, 1), 28))),
       'late', count(*) filter (where pa.paid_on > make_date(split_part(pa.month, '-', 1)::int, split_part(pa.month, '-', 2)::int, least(greatest(pr.due_day, 1), 28))))
       from public.payments pa join public.properties pr on pr.id = pa.property_id
       where pa.kind = 'kira' and pa.status in ('approved','partial') and pa.paid_on is not null and pa.month = to_char(now() - interval '1 month', 'YYYY-MM')),
    'series', (select coalesce(jsonb_agg(jsonb_build_object('d', g::date,
                 'landlords', (select count(*) from public.profiles where role = 'landlord' and created_at::date = g::date),
                 'tenants', (select count(*) from public.profiles where role <> 'landlord' and created_at::date = g::date)) order by g), '[]'::jsonb)
               from generate_series(current_date - (d - 1), current_date, interval '1 day') g),
    -- Kurum kiraları (AVM, depo, GYO, site): tahsil edilen kira ve ciro farkı (tahakkukta TL'ye çevrilmiş tutar).
    'orgRent', jsonb_build_object(
       'month', (select public.admin_collected(array['kira','ciro'], to_char(now(), 'YYYY-MM'))),
       'prevMonth', (select public.admin_collected(array['kira','ciro'], to_char(now() - interval '1 month', 'YYYY-MM')))),
    -- Aidat hacmi: bireysel mülklerin onaylı aidat ödemeleri + sitelerde tahsil edilen aidat (yakıt, demirbaş, özel toplama dahil).
    'aidat', jsonb_build_object(
       'month', (select coalesce(sum(amount), 0) from public.payments where kind = 'aidat' and status in ('approved','partial') and month = to_char(now(), 'YYYY-MM')),
       'prevMonth', (select coalesce(sum(amount), 0) from public.payments where kind = 'aidat' and status in ('approved','partial') and month = to_char(now() - interval '1 month', 'YYYY-MM')),
       'siteMonth', (select public.admin_collected(array['aidat','yakit','demirbas','ozel'], to_char(now(), 'YYYY-MM'))),
       'sitePrev', (select public.admin_collected(array['aidat','yakit','demirbas','ozel'], to_char(now() - interval '1 month', 'YYYY-MM')))),
    -- Tahmini gelirin tabanı: ödeyen mülk sahipleri paket, dönem (aylık / yıllık) ve mülk adedine göre (fiyat uygulamada).
    'revenueBase', (select coalesce(jsonb_agg(x), '[]'::jsonb) from (
       -- Adet: yöneticinin verdiği pakette subscriptions.units, mağaza ürününde kimlikteki sayı ("bes_5_yillik"), yoksa 1.
       select o.a ->> 'plan' as plan, coalesce(sb.product_id, '') ~* '(yillik|yearly|annual)' as yearly, count(*) as owners,
              sum(greatest(coalesce(sb.units, (regexp_match(coalesce(sb.product_id, ''), '_([0-9]+)_(aylik|yillik)'))[1]::int, 1), 1)) as units
       from owners o left join public.subscriptions sb on sb.user_id = o.id
       where (o.a ->> 'subscribed')::boolean group by 1, 2) x),
    -- Kurumlar: sayı, sektör dağılımı, yönetilen birim (site dairesi, mağaza, depo) ve sözleşmedeki adet.
    'orgs', (select jsonb_build_object(
       'total', count(*), 'active', count(*) filter (where status = 'active'),
       'bySector', (select coalesce(jsonb_object_agg(sector, n), '{}'::jsonb) from (select sector, count(*) n from public.organizations group by 1) s),
       'units', (select count(*) from public.site_units),
       'contracted', coalesce(sum(units), 0),
       'ending', count(*) filter (where contract_until is not null and contract_until < current_date + 60)) from public.organizations)
  ) into res;
  return res;
end $function$;

CREATE OR REPLACE FUNCTION public.billing_reminders(today date DEFAULT ((now() AT TIME ZONE 'Europe/Istanbul'::text))::date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare n int;
begin
  with due as (
    select s.user_id, s.product_id, s.period_type, s.store, s.expires_at
      from public.subscriptions s
     where s.active and s.will_renew and coalesce(s.store, '') not in ('admin', 'promotional') and coalesce(s.environment, '') <> 'sandbox' and s.expires_at is not null
       and (s.expires_at at time zone 'Europe/Istanbul')::date = today + 1
  ), ins as (
    insert into public.notifications (user_id, title, body, url, tag)
    select d.user_id,
      case when d.period_type in ('trial','intro') then 'Ücretsiz denemen yarın bitiyor' else 'Aboneliğin yarın yenilenecek' end,
      case when d.period_type in ('trial','intro') then 'Yarın ilk ödemen alınacak.' else 'Yarın ödemen alınacak.' end
        || ' Paket: ' || case public.plan_of(d.product_id) when 'tek' then 'Başlangıç' when 'bes' then 'Profesyonel' when 'kurumsal' then 'Kurumsal' else 'Abonelik' end
        || coalesce(' · ' || public.product_units(d.product_id)::text || ' mülk', '')
        || case when d.product_id ~ '_yillik$' then ' · yıllık' when d.product_id ~ '_aylik$' then ' · aylık' else '' end
        || '. İptal etmek istersen ' || case d.store when 'app_store' then 'App Store' when 'play_store' then 'Google Play' else 'ödeme' end
        || ' abonelik ayarlarından bugün iptal edebilirsin.',
      '/uygulama/ayarlar', 'bill-' || to_char(today + 1, 'YYYYMMDD')
      from due d
    on conflict do nothing
    returning 1
  )
  select count(*) into n from ins;
  return n;
end $function$;

-- ---------------------------------------------------------------------
-- 3. Günlük uzlaştırma adayları (yalnız service_role)
-- ---------------------------------------------------------------------
create or replace function public.billing_reconcile_candidates() returns setof uuid
language sql stable security definer set search_path = public as $$
  select s.user_id from public.subscriptions s
   where coalesce(s.store, '') not in ('', 'admin', 'promotional')
     and s.expires_at is not null
     and s.expires_at < now() + interval '2 days'
     and s.expires_at > now() - interval '30 days'
   order by s.expires_at
$$;
revoke execute on function public.billing_reconcile_candidates() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then grant execute on function public.billing_reconcile_candidates() to service_role; end if;
end $$;

-- ---------------------------------------------------------------------
-- 4. Hibe (admin / promotional) satırı mağaza eşitlemesiyle ezilmez
-- ---------------------------------------------------------------------
create or replace function public.guard_grant() returns trigger
language plpgsql set search_path = public as $$
begin
  -- Yalnız service_role (billing edge işlevi): yönetici işlevleri (security definer) ve SQL bu denetimden geçer.
  if current_user = 'service_role' and old.active and (old.expires_at is null or old.expires_at > now()) then
    if old.store = 'admin' then return old; end if;
    if old.store = 'promotional' and not (new.active and new.store = 'promotional') then return old; end if;
  end if;
  return new;
end $$;
revoke execute on function public.guard_grant() from public, anon;
drop trigger if exists guard_grant on public.subscriptions;
create trigger guard_grant before update on public.subscriptions for each row execute function public.guard_grant();

-- ===== migration: 20261113140150_rls_performans.sql =====
-- RLS performansı (Supabase performans uyarıları, 2026-11-13: auth_rls_initplan 47 uyarı, unindexed_foreign_keys 79 bilgi)
-- 1. Politikalarda auth.uid() her satır için yeniden hesaplanıyordu; "(select auth.uid())" sorgu başına bir kez hesaplanır (initplan).
--    Anlam değişmez: yalnız çağrı sarılır. Dosya, önceki migration'lar uygulandıktan sonraki politikaları (public şeması) okuyup yeniden yazar;
--    zaten sarılmış çağrılara dokunmaz. Politikanın rolü, komutu, türü (permissive/restrictive) ve ifadesinin geri kalanı aynı kalır.
-- 2. Dizinsiz yabancı anahtarlar: her yabancı anahtarın sütunları için (başka bir dizinin ilk sütunları olarak yoksa) dizin açılır.
--    Silme/güncelleme sırasında ilgili tabloda sıralı tarama ve kilit süresi azalır; tablolar küçük olduğundan kurulum anlıktır.
-- Yeniden çalıştırılabilir: ikinci çalıştırmada yeniden yazılacak politika ve eksik dizin kalmaz.

-- ---------------------------------------------------------------------
-- 0. content_reports.reports_insert: günlük sınırın sayımı politikanın içinde kendi tablosuna alt sorguydu. Politikalar sarılınca (aşağıda)
--    "infinite recursion detected in policy" hatası verir; sayım aynı anlamla bir security definer işleve taşınır (kullanıcının son 24 saatteki bildirimi).
-- ---------------------------------------------------------------------
create or replace function public.reports_today(uid uuid) returns integer
language sql stable security definer set search_path = public as $$
  select count(*)::int from public.content_reports r where r.reporter = uid and r.created_at > now() - interval '1 day'
$$;
drop policy if exists reports_insert on public.content_reports;
create policy reports_insert on public.content_reports for insert to authenticated
  with check (reporter = (select auth.uid()) and status = 'open' and resolution = ''
              and (property_id is null or public.is_member(property_id))
              and public.reports_today((select auth.uid())) < 20);

-- ---------------------------------------------------------------------
-- 1. auth.uid() → (select auth.uid())
-- ---------------------------------------------------------------------
do $$
declare
  p record;
  q text;
  w text;
  wrapped constant text := '( SELECT auth.uid() AS uid)';      -- Postgres'in sarılı çağrıyı yazdığı biçim
  mark constant text := '@@ZATEN_SARILI@@';
  cmd text;
begin
  for p in
    select schemaname, tablename, policyname, qual, with_check from pg_policies
     where schemaname = 'public'
       and (replace(coalesce(qual, ''), wrapped, mark) like '%auth.uid()%' or replace(coalesce(with_check, ''), wrapped, mark) like '%auth.uid()%')
  loop
    q := replace(replace(replace(p.qual, wrapped, mark), 'auth.uid()', '(select auth.uid())'), mark, '(select auth.uid())');
    w := replace(replace(replace(p.with_check, wrapped, mark), 'auth.uid()', '(select auth.uid())'), mark, '(select auth.uid())');
    cmd := format('alter policy %I on %I.%I', p.policyname, p.schemaname, p.tablename);
    if q is not null then cmd := cmd || ' using (' || q || ')'; end if;
    if w is not null then cmd := cmd || ' with check (' || w || ')'; end if;
    execute cmd;
  end loop;
end $$;

-- Depolama: hukuk klasörü yazma politikası (storage.objects; aynı kalıpla, yalnız çağrı sarılır)
drop policy if exists legal_files_write on storage.objects;
create policy legal_files_write on storage.objects for insert to authenticated
  with check (bucket_id = 'evim' and (storage.foldername(name))[1] = 'hukuk-' || (select auth.uid())::text);

-- ---------------------------------------------------------------------
-- 2. Dizinsiz yabancı anahtarlar
-- ---------------------------------------------------------------------
do $$
declare f record;
begin
  for f in
    select c.conrelid::regclass as tbl, t.relname as tname,
           (select string_agg(quote_ident(a.attname), ', ' order by x.ord) from unnest(c.conkey) with ordinality x(attnum, ord)
              join pg_attribute a on a.attrelid = c.conrelid and a.attnum = x.attnum) as cols,
           (select string_agg(a.attname, '_' order by x.ord) from unnest(c.conkey) with ordinality x(attnum, ord)
              join pg_attribute a on a.attrelid = c.conrelid and a.attnum = x.attnum) as colnames
      from pg_constraint c
      join pg_class t on t.oid = c.conrelid
      join pg_namespace n on n.oid = t.relnamespace
     where c.contype = 'f' and n.nspname = 'public' and t.relkind = 'r'
       and not exists (
         select 1 from pg_index i
          where i.indrelid = c.conrelid and i.indisvalid and i.indpred is null
            and cardinality(string_to_array(i.indkey::text, ' ')) >= cardinality(c.conkey)
            and (string_to_array(i.indkey::text, ' ')::int2[])[1:cardinality(c.conkey)] <@ c.conkey)
  loop
    execute format('create index if not exists %I on %s (%s)', left(f.tname || '_' || f.colnames || '_fk', 63), f.tbl, f.cols);
  end loop;
end $$;

-- ===== migration: 20261113141557_sistem_mesaji.sql =====
-- sistem mesaji
-- Sorun: sohbetteki olay satırları ("Talep durumu: …", "… kirası onaylandı") from_role = 'system' ile istemciden doğrudan yazılıyordu; ekleme
-- politikası system satırına her üyeye izin verdiği için üyenin herkese "sistem" görünümlü, istediği metni yazabilmesi mümkündü.
-- Bu migration: post_system_message(p_property, p_kind, p_payload). İşlev (1) oturum ve askı denetler, (2) çağıranın mülkte mesaj yazma yetkisini
-- (member_can 'message', eski ekleme politikasıyla aynı), (3) türün bilinen 23 türden biri olduğunu, (4) olayı çağıranın tarafının yapabildiğini
-- (ör. kiracı ekleme / çıkarma, yenileme teklifi mülk sahibi tarafının; talebi kapatma ve teklifi kabul kiracının), (5) metnin türün kalıbına
-- (Türkçe ya da İngilizce) uyduğunu denetler ve satırı çağıranın kimliğiyle (by_user) yazar: engelleyen kişi engellediğinin satırını göremez
-- (messages_select, migration yetki_duzeltmeleri). Kalıplar app/src/domain/system-message.js ile birebir aynıdır.
-- Eski istemci (doğrudan insert) çalışmaya devam eder: messages_insert'teki system dalı bu migrationda KALIR; yeni istemci yalnız bu işlevi kullanır.
-- Dal, bu PR'ın DIŞINDA bekleyen specs/followup-migrations/20261113141559_sistem_mesaji_kapat.sql ile kaldırılır; o migration yeni site yayına çıktıktan en az 24 saat sonra,
-- ikinci bir PR'la uygulanır (README.md orada).
-- Yeniden çalıştırılabilir.

create or replace function public.post_system_message(p_property text, p_kind text, p_payload jsonb default '{}'::jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  d constant text := '[^\n\r]{1,240}';        -- olaya bağlı değişken parça (başlık, ad, tutar, ay)
  v_side text;
  v_pat text;
  v_text text := p_payload ->> 'text';
  v_id text := coalesce(nullif(p_payload ->> 'id', ''), gen_random_uuid()::text);
  v_req text := nullif(p_payload ->> 'req', '');
  v_at timestamptz;
begin
  if uid is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.is_banned() then raise exception 'Hesap askıya alındı' using errcode = '42501'; end if;
  if p_property is null or not public.member_can(p_property, 'message') then
    raise exception 'Bu mülkte mesaj yazma yetkin yok' using errcode = '42501';
  end if;

  select k.side, replace(k.pattern, '{D}', d) into v_side, v_pat
    from (values
      ('request_status',    null,       '^(Talep durumu|Request status): {D}$'),
      ('request_decision',  null,       '^(Ek talep|Extra request): {D}$'),
      ('cost_approved',     null,       '^(Masraf paylaşımı onaylandı|Cost split approved): {D}$'),
      ('cost_proposed',     null,       '^(Masraf önerisi|Cost proposal): {D}$'),
      ('request_closed',    'tenant',   '^(Talep kapatıldı|Request closed): {D}$'),
      ('request_opened',    null,       '^(Yeni talep açıldı|New request opened): {D}$'),
      ('payment_approved',  'landlord', '^{D} (aidatı onaylandı|kirası onaylandı|dues approved|rent approved)$'),
      ('payment_uploaded',  null,       '^{D} (aidatı için dekont yüklendi|kirası için dekont yüklendi|dues receipt uploaded|rent: receipt uploaded)( (\(kısmi|\(partial): {D}\))?$'),
      ('payment_rejected',  'landlord', '^{D} (dekontu reddedildi|receipt rejected): {D}$'),
      ('document_uploaded', null,       '^{D} (yüklendi|uploaded): {D}$'),
      ('tenant_added',      'landlord', '^{D} (mülke kiracı olarak eklendi|was added as a tenant)$'),
      ('tenant_removed',    'landlord', '^{D} (mülkten çıkarıldı|was removed from the property)$'),
      ('quote_added',       null,       '^(Yeni usta teklifi|New contractor quote): {D}$'),
      ('vendor_chosen',     null,       '^(Talep için usta seçildi|Tradesperson chosen for request): {D}$'),
      ('invoice_added',     null,       '^(Talep faturası|Request invoice): {D}$'),
      ('renewal_offer',     'landlord', '^(Yenileme teklifi|Renewal offer): {D}$'),
      ('renewal_accepted',  'tenant',   '^(Yenileme teklifi kabul edildi|Renewal offer accepted): {D}$'),
      ('renewal_withdrawn', 'landlord', '^(Yenileme teklifi geri çekildi|Renewal offer withdrawn)$'),
      ('inspect_approved',  null,       '^(Giriş tutanağı (kiracı|mülk sahibi) tarafından onaylandı|Move-in report approved by the (tenant|landlord))$'),
      ('moveout_started',   null,       '^(Çıkış süreci başlatıldı ·|Move-out started ·) {D}$'),
      ('moveout_approved',  null,       '^(Çıkış hesabı (kiracı|mülk sahibi) tarafından onaylandı|Move-out settlement approved by the (tenant|landlord))( (· iade|· refund): {D})?$'),
      ('moveout_cancelled', null,       '^(Çıkış süreci iptal edildi|Move-out cancelled)$'),
      ('deposit_refunded',  'landlord', '^(Depozito iadesi yapıldı|Deposit refunded): {D}$')
    ) as k(kind, side, pattern)
   where k.kind = p_kind;
  if v_pat is null then raise exception 'Bilinmeyen sistem mesajı türü' using errcode = '22023'; end if;
  if v_side is not null and v_side <> public.msg_side(p_property) then
    raise exception 'Bu olayı bu taraf yapamaz' using errcode = '42501';
  end if;
  if v_text is null or v_text !~ v_pat then raise exception 'Sistem mesajı metni türüne uymuyor' using errcode = '22023'; end if;
  if v_id !~ '^[A-Za-z0-9_.:-]{1,64}$' then raise exception 'Geçersiz mesaj kimliği' using errcode = '22023'; end if;

  if v_req is not null and not exists (select 1 from public.requests r where r.id = v_req and r.property_id = p_property) then v_req := null; end if;
  begin v_at := (p_payload ->> 'at')::timestamptz; exception when others then v_at := null; end;
  if v_at is null or v_at > now() + interval '5 minutes' or v_at < now() - interval '7 days' then v_at := now(); end if;

  -- Aynı kimlik ikinci kez gelirse (eşitleme yarıda kesilip yeniden denenir) atlanır.
  insert into public.messages (id, property_id, from_role, by_user, body, at, req_id)
  values (v_id, p_property, 'system', uid, v_text, v_at, v_req)
  on conflict (id) do nothing;
  return v_id;
end $$;

revoke execute on function public.post_system_message(text, text, jsonb) from public, anon;
grant execute on function public.post_system_message(text, text, jsonb) to authenticated;

-- ===== migration: 20261113145940_saklama_sureleri.sql =====
-- saklama süreleri
-- Yeni gizlilik ve hesap silme sayfaları (gizlilik, hesap-silme) saklama süreleri vaat eder; kod bunları şimdiye kadar uygulamıyordu:
--  1. prune_logs(): mail_outbox satırları 90 gün sonra silinir (gönderilmiş, başarısız ya da takılı kalmış: hepsi; adres taşıdıkları için bekletilmez);
--     çözülmüş (status = 'done') destek talepleri 6 ay sonra silinir. support_requests'te güncelleme zamanı sütunu yoktur: kapanış anı bilinmediği için
--     created_at + status = 'done' kullanılır (talep en erken oluşturulduktan 6 ay sonra, çözülmüşse silinir). Hukuki talepler (legal_requests) hesapla
--     birlikte silinir (user_id ... on delete cascade); admin_audit değişmez (politika 10 yıla kadar der).
--  2. delete_my_account(): silmeden önce kişinin destek taleplerini anonimleştirir (ad 'silindi'; e-posta, telefon, şirket, mesaj ve ayrıntı boşaltılır;
--     talep ve durum kalır, user_id zaten on delete set null), hesap silindi e-postası kuyruğa yalnız gerekli alanlarla (adres, dil, ad) yazılır
--     (satır 90 gün sonra prune_logs ile silinir) ve RevenueCat abonesinin silinmesi için revenuecat_deletions kuyruğuna kimlik yazılır.
--     Hukuki talepte contact alanı guard_legal ile değişmezdir ve satır hesap silinince zaten cascade ile gider; ayrıca güncellenmez.
--  3. revenuecat_deletions: billing fonksiyonunun günlük uzlaştırması (RevenueCat DELETE /v1/subscribers/{app_user_id}) bu kuyruğu işler.
-- Eski istemciyle uyumlu: işlev imzaları aynı. Yeniden çalıştırılabilir.

-- ---------------------------------------------------------------------
-- 3. RevenueCat silme kuyruğu (istemciye kapalı: RLS açık, politika yok, yetki yok; yalnız security definer işlev ve service_role)
-- ---------------------------------------------------------------------
create table if not exists public.revenuecat_deletions (
  user_id    uuid primary key,
  created_at timestamptz not null default now()
);
alter table public.revenuecat_deletions enable row level security;
revoke all on public.revenuecat_deletions from anon, authenticated;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then grant select, delete on public.revenuecat_deletions to service_role; end if;
end $$;

-- ---------------------------------------------------------------------
-- 2. Hesabı silme
-- ---------------------------------------------------------------------
create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public as $$
declare mail text; nm text; lg text; uid uuid := auth.uid();
begin
  if uid is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  select u.email::text, p.name, coalesce(p.lang, 'tr') into mail, nm, lg
    from auth.users u left join public.profiles p on p.id = u.id where u.id = uid;
  if mail is not null then
    insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
    values ('account_deleted', mail, lg, jsonb_build_object('name', coalesce(nm, ''), 'by', 'self'), uid::text)
    on conflict do nothing;
  end if;
  update public.support_requests set name = 'silindi', email = '', phone = '', company = '', message = '', details = '{}'::jsonb where user_id = uid;
  insert into public.revenuecat_deletions (user_id) values (uid) on conflict do nothing;
  update public.messages set by_user = null where by_user = uid;
  delete from auth.users where id = uid;
end $$;
grant execute on function public.delete_my_account() to authenticated;

-- Yönetici silmesi de aynı saklama kurallarına uyar: destek talepleri anonimleşir, RevenueCat kuyruğuna kimlik yazılır (denetim ve yönetici kontrolleri aynı).
create or replace function public.admin_delete_user(uid uuid, why text default '')
returns void language plpgsql security definer set search_path = public as $$
declare pr public.profiles; mail text; owned int;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if uid = auth.uid() then raise exception 'Kendi hesabını buradan silemezsin' using errcode = '22023'; end if;
  if exists (select 1 from public.admins where user_id = uid) then raise exception 'Yönetici silinemez' using errcode = '22023'; end if;
  select * into pr from public.profiles where id = uid;
  if not found then raise exception 'Kullanıcı bulunamadı' using errcode = 'P0002'; end if;
  if not exists (select 1 from public.bans where user_id = uid) then raise exception 'Önce hesabı yasakla, sonra sil' using errcode = '22023'; end if;
  select email::text into mail from auth.users where id = uid;
  select count(*) into owned from public.properties where owner_id = uid;
  perform public.audit('user.delete', uid::text, jsonb_build_object('email', coalesce(mail, ''), 'name', coalesce(pr.name, ''), 'role', pr.role,
                                                                      'properties', owned, 'reason', coalesce(trim(why), '')));
  if mail is not null then
    insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
    values ('account_deleted', mail, coalesce(pr.lang, 'tr'),
            jsonb_build_object('name', coalesce(pr.name, ''), 'by', 'admin', 'reason', coalesce(trim(why), '')), uid::text)
    on conflict do nothing;
  end if;
  update public.support_requests set name = 'silindi', email = '', phone = '', company = '', message = '', details = '{}'::jsonb where user_id = uid;
  insert into public.revenuecat_deletions (user_id) values (uid) on conflict do nothing;
  update public.messages set by_user = null where by_user = uid;
  delete from auth.users where id = uid;
end $$;
grant execute on function public.admin_delete_user(uuid, text) to authenticated;

-- ---------------------------------------------------------------------
-- 1. Temizlik
-- ---------------------------------------------------------------------
create or replace function public.prune_logs(days integer default 90) returns integer
language plpgsql security definer set search_path = public as $$
declare n int; m int;
begin
  delete from public.client_errors where at < now() - make_interval(days => greatest(days, 1));
  get diagnostics n = row_count;
  delete from public.function_logs where at < now() - make_interval(days => greatest(days, 1));
  get diagnostics m = row_count;
  delete from public.invite_attempts where at < now() - interval '2 days';
  delete from public.request_log where at < now() - interval '2 days';
  delete from public.mail_outbox where created_at < now() - interval '90 days';
  delete from public.support_requests where status = 'done' and created_at < now() - interval '6 months';
  return n + m;
end $$;

-- ===== migration: 20261118203905_blok_adi_tekrari.sql =====
-- blok adi tekrari
-- Birim etiketinde "Blok" tekrarı önlenir: blok adı zaten "Blok" / "Bloğu" / "Block" ile bitiyorsa ("A Blok", "Gül Bloğu")
-- sona bir daha " Blok" eklenmez ("A Blok Blok No 3" yerine "A Blok No 3"). Bildirim ve e-postalar bu işlevi kullanır.
-- Uygulamadaki karşılığı: app/src/domain/site.js → blockTitle / unitLabel. Eski istemciyi etkilemez (yalnız işlev gövdesi değişir).

create or replace function public.unit_label(unit uuid)
returns text language sql stable security definer set search_path = public as $$
  select case when o.sector = 'site'
              then case when u.block <> '' then btrim(u.block) || case when btrim(u.block) ~* '(^|[[:space:]])(blok|blo[ğĞ]u|block)$' then ' ' else ' Blok ' end else '' end
                   || case when u.no ~ '^[0-9]' then 'No ' else '' end || u.no
              else case when u.block <> '' then u.block || ' · ' else '' end || u.no end
  from public.site_units u join public.organizations o on o.id = u.org_id where u.id = unit
$$;
revoke execute on function public.unit_label(uuid) from public, anon, authenticated;

-- ===== migration: 20261118204243_havale_bilgileri.sql =====
-- havale bilgileri
-- "Havale / EFT ile öde" ekranı: alıcı adı, IBAN, tutar ve açıklama kodu kopyalanabilir gösterilir.
--   * Mülk (kira): properties.bank_iban / bank_holder (mülk sahibi girer), properties.pay_code (açıklama kodu).
--   * Site (aidat): organizations.bank_iban / bank_holder ("Kurum bilgileri" yetkisiyle org_bank_save), site_units.pay_code.
-- Açıklama kodu: 6 karakter, büyük harf + rakam, karışan karakterler yok (0/O, 1/I). Ekstre eşleştirmesinde anahtar olarak kullanılacak.
-- Eski istemciyle uyumlu: yalnız sütun ekler; my_site_units yalnız yeni alan döndürür.

create or replace function public.gen_pay_code()
returns text language sql volatile set search_path = public as $$
  select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random() * 32)::int, 1), '') from generate_series(1, 6)
$$;

alter table public.properties add column if not exists bank_iban text;
alter table public.properties add column if not exists bank_holder text;
alter table public.properties add column if not exists pay_code text default public.gen_pay_code();
alter table public.properties drop constraint if exists properties_bank_iban_check;
alter table public.properties add constraint properties_bank_iban_check check (bank_iban is null or bank_iban ~ '^TR[0-9]{24}$');
alter table public.properties drop constraint if exists properties_bank_holder_check;
alter table public.properties add constraint properties_bank_holder_check check (bank_holder is null or length(bank_holder) <= 120);
create unique index if not exists properties_pay_code_key on public.properties (pay_code);

alter table public.site_units add column if not exists pay_code text default public.gen_pay_code();
create unique index if not exists site_units_pay_code_key on public.site_units (pay_code);

alter table public.organizations add column if not exists bank_iban text;
alter table public.organizations add column if not exists bank_holder text;
alter table public.organizations drop constraint if exists organizations_bank_iban_check;
alter table public.organizations add constraint organizations_bank_iban_check check (bank_iban is null or bank_iban ~ '^TR[0-9]{24}$');
alter table public.organizations drop constraint if exists organizations_bank_holder_check;
alter table public.organizations add constraint organizations_bank_holder_check check (bank_holder is null or length(bank_holder) <= 120);

/** Kurumun banka hesabı (sakinlere gösterilen havale bilgileri). Yalnız "Kurum bilgileri" (org.settings) yetkisi. Boş IBAN → kaldırır. */
create or replace function public.org_bank_save(oid uuid, iban text, holder text)
returns void language plpgsql security definer set search_path = public as $$
declare i text := upper(regexp_replace(coalesce(iban, ''), '[[:space:]]', '', 'g'));
begin
  if not public.org_can(oid, 'org.settings') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  if i <> '' and i !~ '^TR[0-9]{24}$' then raise exception 'IBAN geçersiz: TR ile başlayan 26 karakter olmalı' using errcode = '22023'; end if;
  update public.organizations set bank_iban = nullif(i, ''), bank_holder = nullif(btrim(coalesce(holder, '')), '') where id = oid;
end $$;
revoke execute on function public.org_bank_save(uuid, text, text) from public, anon;
grant execute on function public.org_bank_save(uuid, text, text) to authenticated;

create or replace function public.my_site_units()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'unit_id', u.id, 'org_id', o.id, 'org', o.name, 'sector', o.sector, 'block', u.block, 'no', u.no, 'area', u.area, 'aidat', u.aidat,
    'payer', u.payer, 'role', l.role, 'rent', u.rent,
    'payer_effective', public.site_payer(u.id), 'pays', public.site_payer(u.id) = l.role, 'currency', u.currency, 'turnover_rate', u.turnover_rate,
    'lease_start', u.lease_start, 'lease_end', u.lease_end,
    -- havale_bilgileri: yönetimin banka hesabı ve dairenin açıklama kodu (Havale / EFT bilgileri ekranı)
    'bank_iban', o.bank_iban, 'bank_holder', coalesce(nullif(o.bank_holder, ''), o.name), 'pay_code', u.pay_code,
    'deposit', case when u.deposit_amount is null then null else jsonb_build_object('amount', u.deposit_amount, 'currency', u.deposit_currency,
      'kind', u.deposit_kind, 'on', u.deposit_on, 'bank', u.deposit_bank, 'until', u.deposit_until,
      'returned_on', u.deposit_returned_on, 'returned', u.deposit_returned, 'cut_reason', u.deposit_cut_reason) end,
    'property_id', (select p.id from public.properties p where p.site_unit_id = u.id
                     and (p.owner_id = auth.uid() or exists (select 1 from public.memberships m where m.property_id = p.id and m.user_id = auth.uid()))
                     limit 1)) order by o.name, u.block, u.no), '[]'::jsonb)
  from (select unit_id, case when bool_or(role = 'malik') then 'malik' else 'kiraci' end as role
          from public.site_links(auth.uid()) group by unit_id) l
  join public.site_units u on u.id = l.unit_id join public.organizations o on o.id = u.org_id
$$;
grant execute on function public.my_site_units() to authenticated;

-- ===== migration: 20261118214244_site_sozlesmeler.sql =====
-- site sozlesmeler
-- Hizmet ve tedarikçi sözleşmeleri (asansör bakımı, sigorta, temizlik, güvenlik…): firma, tür, başlangıç/bitiş, tutar, not.
-- Bitişe kalan gün sözleşmedeki hatırlatma günlerinden birine eşitse (varsayılan 30, 15, 7) "Giderler" yetkisi olan yöneticilere
-- bildirim gider (bildirim tetikleyicisi telefon bildirimini ve e-postayı gönderir). Her gün 09:10 İstanbul'da çalışır.
-- Bitiş tarihi uzatılırsa (yenileme) hatırlatmalar yeni tarihe göre yeniden kurulur (etikette bitiş tarihi var).
-- Yeni tablo ve işlev; eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.site_contracts (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null references public.organizations(id) on delete cascade,
  kind        text not null default 'diger' check (kind in ('asansor','sigorta','temizlik','guvenlik','bahce','bakim','diger')),
  vendor      text not null check (length(btrim(vendor)) between 1 and 120),
  phone       text not null default '' check (length(phone) <= 30),
  starts_on   date,
  ends_on     date not null,
  amount      numeric check (amount is null or amount >= 0),
  period      text not null default 'yillik' check (period in ('aylik','yillik','tek')),
  remind_days int[] not null default '{30,15,7}' check (cardinality(remind_days) between 1 and 5 and 0 < all (remind_days) and 366 > all (remind_days)),
  note        text not null default '' check (length(note) <= 500),
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  check (starts_on is null or starts_on <= ends_on)
);
create index if not exists site_contracts_org on public.site_contracts (org_id, ends_on);
alter table public.site_contracts enable row level security;
drop policy if exists not_banned on public.site_contracts;
create policy not_banned on public.site_contracts as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());
drop policy if exists sc_read on public.site_contracts;
create policy sc_read on public.site_contracts for select to authenticated
  using (public.org_can(org_id, 'expenses.manage') or public.org_can(org_id, 'reports.view') or public.is_admin());
drop policy if exists sc_write on public.site_contracts;
create policy sc_write on public.site_contracts for all to authenticated
  using (public.org_can(org_id, 'expenses.manage')) with check (public.org_can(org_id, 'expenses.manage'));
grant select, insert, update, delete on public.site_contracts to authenticated;

/** Sözleşme bitiş hatırlatması: bitişe kalan gün hatırlatma günlerinden biriyse "Giderler" yetkisi olan yöneticilere bildirim. */
create or replace function public.site_contract_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  insert into public.notifications (user_id, title, body, url, tag)
  select p.u, c.vendor || ': sözleşme ' || (c.ends_on - today) || ' gün sonra bitiyor',
         'Bitiş ' || to_char(c.ends_on, 'DD.MM.YYYY') || '. Yenilemeyi ya da yeni teklif almayı planla.',
         '/uygulama/site/sozlesmeler', 'contract-' || c.id || '-' || c.ends_on || '-' || (c.ends_on - today)
  from public.site_contracts c join public.organizations o on o.id = c.org_id and o.status = 'active'
  cross join lateral public.org_people(c.org_id, 'expenses.manage') p(u)
  where (c.ends_on - today) = any (c.remind_days)
  on conflict do nothing;
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_contract_reminders(date) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-site-contracts';
    perform cron.schedule('anahtar-site-contracts', '10 6 * * *', 'select public.site_contract_reminders()');
  end if;
end $$;

-- ===== migration: 20261118230222_ekstre_eslestirme.sql =====
-- ekstre eslestirme
-- Banka ekstresinden aidat ve kira tahsilatı: yönetici ekstreyi yükler, uygulama gelen ödemeleri dairelerin açıklama koduna
-- (havale_bilgileri → site_units.pay_code) ve kişi adına göre eşleştirir; yönetici onaylayınca ödeme işlenir.
-- Dosya ve açıklama metni saklanmaz: yalnız hareketin parmak izi (tarih, tutar, açıklama ve dekont no'dan istemcide üretilen özet),
-- tarihi, tutarı ve kapattığı tahakkuklar tutulur; aynı hareket ikinci kez işlenemez.
-- Yeni tablo ve işlev; eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.site_bank_txns (
  id          uuid primary key default gen_random_uuid(),
  org_id      uuid not null references public.organizations(id) on delete cascade,
  fp          text not null check (fp ~ '^[0-9a-f]{16}$'),
  txn_date    date not null,
  amount      numeric not null check (amount > 0),
  bank        text not null default '' check (length(bank) <= 40),
  charge_ids  uuid[] not null default '{}',
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now(),
  unique (org_id, fp)
);
alter table public.site_bank_txns enable row level security;
drop policy if exists not_banned on public.site_bank_txns;
create policy not_banned on public.site_bank_txns as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());
drop policy if exists sbt_read on public.site_bank_txns;
create policy sbt_read on public.site_bank_txns for select to authenticated
  using (public.org_can(org_id, 'payments.approve') or public.is_admin());
-- Yazma yalnız site_bank_apply ile (tahakkuk güncellemesiyle aynı işlemde).
grant select on public.site_bank_txns to authenticated;

/** Ekstredeki bir gelen ödemeyi işler: tahakkukların ödenen tutarına ekler (tamamlanırsa "ödendi"), ödeme tarihi işlem tarihi,
    yöntem havale. Yetki: "Dekont onayı". Tahakkuklar kurumun olmalı ve açık (open / partial / rejected / review) olmalı;
    dağıtılan toplam hareket tutarını aşamaz. Aynı parmak izi ikinci kez gelirse hiçbir şey değişmez ve false döner. */
create or replace function public.site_bank_apply(oid uuid, fp text, txn_date date, amount numeric, bank text, charge_ids uuid[], amounts numeric[])
returns boolean language plpgsql security definer set search_path = public as $$
declare i int; ch public.site_charges; total numeric := 0; newpaid numeric;
begin
  if not public.org_can(oid, 'payments.approve') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  if coalesce(array_length(charge_ids, 1), 0) = 0 or array_length(charge_ids, 1) <> coalesce(array_length(amounts, 1), 0) then
    raise exception 'Eşleşen tahakkuk yok' using errcode = '22023'; end if;
  if amount is null or amount <= 0 then raise exception 'Tutar geçersiz' using errcode = '22023'; end if;
  for i in 1 .. array_length(amounts, 1) loop
    if amounts[i] is null or amounts[i] <= 0 then raise exception 'Tutar geçersiz' using errcode = '22023'; end if;
    total := total + amounts[i];
  end loop;
  if total > amount + 0.005 then raise exception 'Dağıtılan tutar ödemeyi aşıyor' using errcode = '22023'; end if;
  insert into public.site_bank_txns (org_id, fp, txn_date, amount, bank, charge_ids)
  values (oid, site_bank_apply.fp, site_bank_apply.txn_date, site_bank_apply.amount, left(coalesce(bank, ''), 40), site_bank_apply.charge_ids)
  on conflict on constraint site_bank_txns_org_id_fp_key do nothing;
  if not found then return false; end if;
  for i in 1 .. array_length(charge_ids, 1) loop
    select * into ch from public.site_charges c where c.id = charge_ids[i] and c.org_id = oid for update;
    if not found or ch.status not in ('open','partial','rejected','review') then
      raise exception 'Tahakkuk bulunamadı ya da zaten ödenmiş' using errcode = '22023'; end if;
    newpaid := case when ch.status = 'partial' then ch.paid_amount else 0 end + amounts[i];
    update public.site_charges set status = case when newpaid >= ch.amount then 'paid' else 'partial' end, paid_amount = newpaid,
           paid_on = site_bank_apply.txn_date, method = 'havale', reject_reason = null, updated_at = now()
     where id = ch.id;
  end loop;
  return true;
end $$;
revoke execute on function public.site_bank_apply(uuid, text, date, numeric, text, uuid[], numeric[]) from public, anon;
grant execute on function public.site_bank_apply(uuid, text, date, numeric, text, uuid[], numeric[]) to authenticated;

-- ===== migration: 20261118235239_ekstre_kira.sql =====
-- ekstre kira
-- Bireysel mülk sahibi için banka ekstresinden kira (ve kiracının ödediği aidat) tahsilatı: kurum panelindeki ekstre_eslestirme'nin
-- mülk sahibi karşılığı. Eşleşen ödeme payments satırına "havale" olarak yazılır (tam ise onaylı, değilse kısmi).
-- Dosya ve açıklama saklanmaz: yalnız parmak izi, tarih, tutar ve kapatılan aylar. Aynı hareket aynı mülk sahibinde ikinci kez işlenmez.
-- Yeni tablo ve işlev; eski kodla uyumlu, yeniden çalıştırılabilir.

create table if not exists public.rent_bank_txns (
  id          uuid primary key default gen_random_uuid(),
  owner_id    uuid not null references public.profiles(id) on delete cascade,
  property_id text not null references public.properties(id) on delete cascade,
  fp          text not null check (fp ~ '^[0-9a-f]{16}$'),
  txn_date    date not null,
  amount      numeric not null check (amount > 0),
  bank        text not null default '' check (length(bank) <= 40),
  refs        text[] not null default '{}',
  created_by  uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at  timestamptz not null default now(),
  unique (owner_id, fp)
);
create index if not exists rent_bank_txns_prop on public.rent_bank_txns (property_id);
alter table public.rent_bank_txns enable row level security;
drop policy if exists not_banned on public.rent_bank_txns;
create policy not_banned on public.rent_bank_txns as restrictive for all to authenticated using (not public.is_banned()) with check (not public.is_banned());
drop policy if exists rbt_read on public.rent_bank_txns;
create policy rbt_read on public.rent_bank_txns for select to authenticated
  using (owner_id = (select auth.uid()) or public.member_can(property_id, 'decide') or public.is_admin());
grant select on public.rent_bank_txns to authenticated;

/** Ekstredeki bir gelen ödemeyi mülkün kira / aidat aylarına işler. Yetki: mülkte karar yetkisi (mülk sahibi ya da emlakçı).
    kinds[i] 'kira' | 'aidat', months[i] 'YYYY-MM', amounts[i] bu harekette o aya düşen tutar, complete[i] ay tamamlanıyor mu
    (beklenen tutarı uygulama hesaplar: kira artışı, stopaj). Onaylanmış ay değiştirilemez; dağıtılan toplam hareketi aşamaz.
    Aynı parmak izi ikinci kez gelirse hiçbir şey değişmez ve false döner. */
create or replace function public.rent_bank_apply(pid text, fp text, txn_date date, amount numeric, bank text,
                                                  kinds text[], months text[], amounts numeric[], complete boolean[])
returns boolean language plpgsql security definer set search_path = public as $$
declare i int; n int := coalesce(array_length(months, 1), 0); owner uuid; total numeric := 0; cur public.payments; base numeric; rlist text[] := '{}';
begin
  if not public.member_can(pid, 'decide') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  if n = 0 or coalesce(array_length(kinds, 1), 0) <> n or coalesce(array_length(amounts, 1), 0) <> n or coalesce(array_length(complete, 1), 0) <> n then
    raise exception 'Eşleşen ay yok' using errcode = '22023'; end if;
  if amount is null or amount <= 0 then raise exception 'Tutar geçersiz' using errcode = '22023'; end if;
  for i in 1 .. n loop
    if kinds[i] not in ('kira','aidat') or months[i] !~ '^\d{4}-(0[1-9]|1[0-2])$' or amounts[i] is null or amounts[i] <= 0 then
      raise exception 'Ay ya da tutar geçersiz' using errcode = '22023'; end if;
    total := total + amounts[i];
    rlist := rlist || (kinds[i] || ':' || months[i]);
  end loop;
  if total > amount + 0.005 then raise exception 'Dağıtılan tutar ödemeyi aşıyor' using errcode = '22023'; end if;
  select owner_id into owner from public.properties where id = pid;
  insert into public.rent_bank_txns (owner_id, property_id, fp, txn_date, amount, bank, refs)
  values (owner, pid, rent_bank_apply.fp, rent_bank_apply.txn_date, rent_bank_apply.amount, left(coalesce(bank, ''), 40), rlist)
  on conflict on constraint rent_bank_txns_owner_id_fp_key do nothing;
  if not found then return false; end if;
  for i in 1 .. n loop
    select * into cur from public.payments p where p.property_id = pid and p.month = months[i] and p.kind = kinds[i] for update;
    if found and cur.status = 'approved' then raise exception 'Bu ay zaten onaylanmış' using errcode = '22023'; end if;
    base := case when found and cur.status = 'partial' then coalesce(cur.amount, 0) else 0 end;
    insert into public.payments (property_id, month, kind, status, amount, paid_on, method, approved_at, reject_reason, updated_at)
    values (pid, months[i], kinds[i], case when complete[i] then 'approved' else 'partial' end, base + amounts[i], rent_bank_apply.txn_date, 'havale',
            case when complete[i] then now() end, null, now())
    on conflict (property_id, month, kind) do update set status = excluded.status, amount = excluded.amount, paid_on = excluded.paid_on,
      method = 'havale', approved_at = excluded.approved_at, reject_reason = null, updated_at = now();
  end loop;
  return true;
end $$;
revoke execute on function public.rent_bank_apply(text, text, date, numeric, text, text[], text[], numeric[], boolean[]) from public, anon;
grant execute on function public.rent_bank_apply(text, text, date, numeric, text, text[], text[], numeric[], boolean[]) to authenticated;

-- ===== migration: 20261120133515_sistem_mesaji_kapat.sql =====
-- sistem mesaji kapat
-- Yeni istemci (post_system_message / site_resident_code kullanan) yayında; bu migration eski istemci yollarını kapatır.
-- Sonuç: from_role = 'system' satırı yalnız post_system_message (security definer) ve sunucu işlevleriyle (accept_invite vb.) yazılır;
-- Yeniden çalıştırılabilir.

drop policy if exists messages_insert on public.messages;
create policy messages_insert on public.messages for insert to authenticated
  with check (public.member_can(property_id, 'message')
              and by_user = (select auth.uid())
              and from_role = public.msg_side(property_id));

-- ===== migration: 20261120133518_site_residents_kod_gizle.sql =====
-- site_residents.code sütununu istemciden gizle
-- Yeni istemci (post_system_message / site_resident_code kullanan) yayında; bu migration eski istemci yollarını kapatır.
-- Sonuç: authenticated rolü code dışındaki sütunları okur; code yalnız site_resident_code(p_resident) ile ("Malik ve kiracılar" yetkisi) okunur.
-- Yazma kısıtı (code yazılamaz) davet_kodlari migrationında zaten vardır; burada yeniden verilir (yeniden çalıştırılabilir).
-- Yeni bir sütun eklenirse okuma listesine de eklenmelidir (tests/davet-kodlari.sql.spec.mjs bütün sütunların okunabildiğini denetler).
-- Yeniden çalıştırılabilir.

alter table public.site_residents add column if not exists mailed_at timestamptz;
revoke select, insert, update on public.site_residents from authenticated;
grant select (id, org_id, unit_id, user_id, role, name, phone, email, lives_here, created_at, invited_at, mailed_at) on public.site_residents to authenticated;
grant insert (org_id, unit_id, user_id, role, name, phone, email, lives_here, invited_at) on public.site_residents to authenticated;
grant update (org_id, unit_id, user_id, role, name, phone, email, lives_here, invited_at) on public.site_residents to authenticated;

-- ===== migration: 20261120135929_abonelik_erisim.sql =====
-- Abonelik ve erişim açıkları (denetim, 2026-11-20). Yeniden çalıştırılabilir; eski istemciyle uyumlu.
-- 1. require_access: yalnız mülk sahibi/yöneticisi olarak yazan kişiyi engeller. Sonradan "mülk sahibi" rolü eklemiş bir kiracının
--    (add_landlord_role) deneme süresi bitince, kiracı olduğu evde dekont yüklemesi / talep açması artık engellenmez.
-- 2. guard_unit_limit_update: satın alınan adetten fazla mülkü olan sahibin, sınırın dışında kalan (en yeni) mülklerine yazması reddedilir
--    (EV403, "Paket sınırı"); okuma ve silme serbest. Mülk eklemeyi zaten guard_unit_limit sınırlıyordu (yalnız INSERT).
-- 3. trial_reminders: uygulama içi (30 gün) deneme bitmeden 3 gün ve 1 gün kala, bitince bildirim; her aşama bir kez.
--    Günlük billing_reminders cron'una eklendi (yeni gizli anahtar yok). E-posta ayrıca yazılmaz: bildirim eklenince push işlevi e-postayı zaten gönderir ve kullanıcının e-posta kapatma tercihine uyar (etiket trial-N; yalnız bill-/acct- etiketleri tercihi aşar).

-- ---- 1. require_access -----------------------------------------------------------------------------------------------------
create or replace function public.require_access()
returns trigger language plpgsql security definer set search_path = public as $$
declare pid text;
begin
  if auth.uid() is null then return new; end if;
  if (select role from public.profiles where id = auth.uid()) = 'landlord'
     and not public.has_access(auth.uid()) then
    pid := to_jsonb(new) ->> case when tg_table_name = 'properties' then 'id' else 'property_id' end;
    -- Kiracı olarak yazıyorsa (mülkün sahibi değil, o mülkte kiracı üyeliği var) mülk sahibinin aboneliği aranmaz.
    if pid is not null
       and not exists (select 1 from public.properties where id = pid and owner_id = auth.uid())
       and exists (select 1 from public.memberships where property_id = pid and user_id = auth.uid() and role = 'tenant')
       and not exists (select 1 from public.memberships where property_id = pid and user_id = auth.uid() and role = 'landlord') then
      return new;
    end if;
    raise exception 'Abonelik gerekli: deneme süren bitti' using errcode = 'EV402';
  end if;
  return new;
end $$;

-- ---- 2. Paket adedinin altına inme ---------------------------------------------------------------------------------------
create or replace function public.guard_unit_limit_update()
returns trigger language plpgsql security definer set search_path = public as $$
declare lim int; o public.organizations; rnk int;
begin
  if auth.uid() is null or auth.uid() is distinct from old.owner_id or public.is_admin() then return new; end if;
  if coalesce(current_setting('anahtar.system', true), '') = '1' then return new; end if;
  o := public.master_org(old.owner_id);
  lim := case when o.id is not null then o.units else (public.access_state(old.owner_id) ->> 'units')::int end;
  if lim is null then return new; end if;
  select count(*) into rnk from public.properties p
   where (p.owner_id = old.owner_id or (o.id is not null and p.org_id = o.id))
     and (p.created_at, p.id) < (old.created_at, old.id);
  if rnk >= lim then
    raise exception 'Paket sınırı: en fazla % mülk; bu mülk paketinin dışında kaldı (salt okunur). Mülk sil ya da paketini yükselt', lim using errcode = 'EV403';
  end if;
  return new;
end $$;
drop trigger if exists guard_unit_limit_update on public.properties;
create trigger guard_unit_limit_update before update on public.properties for each row execute function public.guard_unit_limit_update();

-- ---- 3. Deneme bitişi hatırlatması ------------------------------------------------------------------------------------------
create table if not exists public.trial_reminder_log (
  user_id uuid not null references public.profiles(id) on delete cascade,
  stage   int  not null check (stage in (3, 1, 0)),
  sent_at timestamptz not null default now(),
  primary key (user_id, stage)
);
alter table public.trial_reminder_log enable row level security;   -- kural yok: yalnız sunucu yazar ve okur
revoke all on public.trial_reminder_log from anon, authenticated;

/** Aboneliği ve kurumu olmayan mülk sahiplerine deneme bitişinden 3 gün / 1 gün önce ve bitince bildirim. Kaç kişiye yazıldığını döner. */
create or replace function public.trial_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare
  r record; left_d int; stg int; ttl text; msg text; en boolean; n int := 0;
  cf timestamptz := public.card_trial_from();
begin
  for r in
    select p.id, p.name, coalesce(p.lang, 'tr') lang,
           coalesce(p.landlord_since, p.created_at) + make_interval(days => public.trial_days() + coalesce(p.extra_trial_days, 0)) trial_end,
           coalesce(p.landlord_since, p.created_at) started, u.email::text email
      from public.profiles p join auth.users u on u.id = p.id
     where p.role = 'landlord'
       and not exists (select 1 from public.subscriptions s where s.user_id = p.id and s.active and (s.expires_at is null or s.expires_at > now()))
       and not exists (select 1 from public.org_members m where m.user_id = p.id)
       and not exists (select 1 from public.admins a where a.user_id = p.id)
       and not exists (select 1 from public.bans b where b.user_id = p.id)
  loop
    continue when cf is not null and r.started >= cf;                       -- kartlı deneme: uygulama içi deneme yok
    continue when lower(coalesce(r.email, '')) like '%@anahtar.io';          -- iç hesaplar
    left_d := (r.trial_end at time zone 'Europe/Istanbul')::date - today;
    stg := case when left_d in (2, 3) then 3 when left_d = 1 then 1 when left_d between -2 and 0 and r.trial_end <= now() then 0 end;   -- bitti: yalnız süre gerçekten dolunca
    continue when stg is null;
    continue when exists (select 1 from public.trial_reminder_log where user_id = r.id and stage = stg);
    en := r.lang = 'en';
    if stg = 0 then
      ttl := case when en then 'Your free trial has ended' else 'Deneme süren bitti' end;
      msg := case when en then 'Choose a plan to keep managing your properties. Your data is kept.'
                  else 'Mülklerini yönetmeye devam etmek için bir paket seç. Verilerin saklanır.' end;
    else
      ttl := case when en then 'Your free trial ends in ' || left_d || (case when left_d = 1 then ' day' else ' days' end)
                  else 'Deneme süren ' || left_d || ' gün sonra bitiyor' end;
      msg := case when en then 'Choose a plan before it ends to keep managing your properties without interruption.'
                  else 'Kesinti olmadan devam etmek için bitmeden bir paket seç.' end;
    end if;
    insert into public.trial_reminder_log (user_id, stage) values (r.id, stg) on conflict do nothing;
    insert into public.notifications (user_id, title, body, url, tag)
    values (r.id, ttl, msg, '/uygulama/ayarlar', 'trial-' || stg) on conflict do nothing;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.trial_reminders(date) from public, anon, authenticated;

-- Günlük cron (billing_reminders) deneme hatırlatmasını da çalıştırır; dönüş değeri (mağaza yenileme bildirimi sayısı) değişmez.
CREATE OR REPLACE FUNCTION public.billing_reminders(today date DEFAULT ((now() AT TIME ZONE 'Europe/Istanbul'::text))::date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare n int;
begin
  with due as (
    select s.user_id, s.product_id, s.period_type, s.store, s.expires_at
      from public.subscriptions s
     where s.active and s.will_renew and coalesce(s.store, '') not in ('admin', 'promotional') and coalesce(s.environment, '') <> 'sandbox' and s.expires_at is not null
       and (s.expires_at at time zone 'Europe/Istanbul')::date = today + 1
  ), ins as (
    insert into public.notifications (user_id, title, body, url, tag)
    select d.user_id,
      case when d.period_type in ('trial','intro') then 'Ücretsiz denemen yarın bitiyor' else 'Aboneliğin yarın yenilenecek' end,
      case when d.period_type in ('trial','intro') then 'Yarın ilk ödemen alınacak.' else 'Yarın ödemen alınacak.' end
        || ' Paket: ' || case public.plan_of(d.product_id) when 'tek' then 'Başlangıç' when 'bes' then 'Profesyonel' when 'kurumsal' then 'Kurumsal' else 'Abonelik' end
        || coalesce(' · ' || public.product_units(d.product_id)::text || ' mülk', '')
        || case when d.product_id ~ '_yillik$' then ' · yıllık' when d.product_id ~ '_aylik$' then ' · aylık' else '' end
        || '. İptal etmek istersen ' || case d.store when 'app_store' then 'App Store' when 'play_store' then 'Google Play' else 'ödeme' end
        || ' abonelik ayarlarından bugün iptal edebilirsin.',
      '/uygulama/ayarlar', 'bill-' || to_char(today + 1, 'YYYYMMDD')
      from due d
    on conflict do nothing
    returning 1
  )
  select count(*) into n from ins;
  -- Deneme hatırlatması başarısız olsa da mağaza yenileme bildirimleri etkilenmez.
  begin
    perform public.trial_reminders(today);
  exception when others then
    raise warning 'trial_reminders başarısız: %', sqlerrm;
    insert into public.function_logs (fn, level, message, detail) values ('billing_reminders', 'error', 'trial_reminders başarısız', left(sqlerrm, 500));
  end;
  return n;
end $function$;
revoke execute on function public.billing_reminders(date) from public, anon, authenticated;

-- ===== migration: 20261123134048_kurum_master_mulk_sahibi.sql =====
-- Kurum master yöneticisi mülk sahibi hesabı olur: ekip hesabı da çevrilir.
-- Sorun: master daveti yeni kişiye "Hesap oluştur" ile EKİP hesabı açtırıyordu. org_master_landlord yalnız kiracı hesabını çevirdiği
-- için master ekip hesabı kalıyor; kurumun mülkleri master'ın hesabına eklendiğinden yönetici panelindeki "Mülk ekle"
-- "Bu hesap mülk sahibi hesabı değil" diye reddediliyordu.
-- Çözüm: org_master_landlord (org_members tetikleyicisi, master atanınca ve davet kabulünde çalışır) başka bir mülk sahibinin ekibinde
-- olmayan ekip hesabını da çevirir; landlord_since o an yazılır (add_landlord_role ile aynı). Yönetici panelinden çevrilemeyecek
-- hesap (başka birinin ekibindeki ekip hesabı, bir eve kiracı olarak bağlı kiracı) master atanamaz, açık uyarı verir.
-- Mevcut master'lar da çevrilir. Eski istemciyle uyumlu; yeniden çalıştırılabilir.

/** Kurumun master yöneticisini mülk sahibi yapar: kiracı hesabı (hiçbir eve kiracı olarak bağlı değilse) ya da ekip hesabı
    (hiçbir mülk sahibinin ekibinde değilse). Diğerlerinde bir şey yapmaz. */
create or replace function public.org_master_landlord(uid uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform set_config('anahtar.system', '1', true);
  update public.profiles set role = 'landlord', landlord_since = coalesce(landlord_since, now())
   where id = uid
     and ((role = 'tenant' and not exists (select 1 from public.memberships m where m.user_id = uid and m.role = 'tenant'))
       or (role = 'team' and not exists (select 1 from public.team_members t where t.member_id = uid)));
  perform set_config('anahtar.system', '', true);
end $$;
revoke execute on function public.org_master_landlord(uuid) from public, anon, authenticated;

create or replace function public.admin_org_set_master(oid uuid, mail text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  uid uuid;
  c text;
  oname text;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  select name into oname from public.organizations where id = oid;
  if not found then raise exception 'Kurum bulunamadı' using errcode = 'P0002'; end if;
  mail := lower(btrim(coalesce(mail, '')));
  if mail !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Geçerli bir e-posta adresi yaz.' using errcode = '22023'; end if;
  select id into uid from auth.users where lower(email) = mail;
  if uid is not null and exists (select 1 from public.profiles where id = uid) then
    -- Master mülk sahibi hesabı olmalı (kurumun mülkleri onun hesabına eklenir). Çevrilemeyecek hesap atanmaz:
    -- başka bir mülk sahibinin ekibindeki ekip hesabı ve bir eve kiracı olarak bağlı kiracı hesabı.
    if exists (select 1 from public.profiles where id = uid and role = 'team') and exists (select 1 from public.team_members where member_id = uid) then
      raise exception 'Bu hesap başka bir mülk sahibinin ekibinde; kurum yöneticisi için mülk sahibi hesabı gerekir.' using errcode = '22023';
    end if;
    if exists (select 1 from public.profiles where id = uid and role = 'tenant') and exists (select 1 from public.memberships m where m.user_id = uid and m.role = 'tenant') then
      raise exception 'Bu hesap bir eve kiracı olarak bağlı; kurum yöneticisi için mülk sahibi hesabı gerekir.' using errcode = '22023';
    end if;
    update public.org_members set is_master = false where org_id = oid and is_master and user_id <> uid;
    insert into public.org_members (org_id, user_id, role_id, is_master) values (oid, uid, null, true)
    on conflict (org_id, user_id) do update set is_master = true, role_id = null;
    perform public.audit('org.master', oid::text, jsonb_build_object('user', uid, 'email', mail));
    insert into public.notifications (user_id, title, body, url, tag)
    values (uid, 'Kurum yöneticisi olarak atandın',
            oname || ' kurumunun yöneticisi oldun. Panelinden ekibi, kişileri ve ayarları yönetebilirsin.',
            '/uygulama', 'acct-org-' || floor(extract(epoch from clock_timestamp()))::text)
    on conflict do nothing;
    return jsonb_build_object('status', 'set', 'user', uid);
  end if;
  delete from public.org_invites where org_id = oid and master and accepted_by is null;
  insert into public.org_invites (org_id, master, email) values (oid, true, mail) returning code into c;
  perform public.audit('org.master_invite', oid::text, jsonb_build_object('email', mail));
  insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
  values ('org_master_invite', mail, 'tr', jsonb_build_object('org', oname, 'code', c), c)
  on conflict do nothing;
  return jsonb_build_object('status', 'invited', 'code', c);
end $$;

create or replace function public.admin_add_property(owner_uid uuid, p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  r text;
  nm text := btrim(coalesce(p ->> 'name', ''));
  pid text;
  o public.organizations;
  lim int;
  n int;
  sd date := coalesce(nullif(p ->> 'start_date', '')::date, current_date);
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  select role into r from public.profiles where id = owner_uid;
  if r is null then raise exception 'Hesap bulunamadı' using errcode = 'P0002'; end if;
  if r = 'team' then raise exception 'Bu hesap ekip hesabı; mülk yalnız mülk sahibi hesabına eklenir. Kurum yöneticisini mülk sahibi hesabıyla yeniden ata.' using errcode = '22023'; end if;
  if r <> 'landlord' then raise exception 'Bu hesap mülk sahibi hesabı değil' using errcode = '22023'; end if;
  if length(nm) < 2 then raise exception 'Mülk adını yaz' using errcode = '22023'; end if;
  insert into public.properties (owner_id, name, addr, prop_type, area, rent, due_day, aidat, deposit, start_date, contract_end)
  values (owner_uid, nm, left(coalesce(p ->> 'addr', ''), 300), coalesce(nullif(p ->> 'prop_type', ''), 'Konut'),
          nullif(p ->> 'area', '')::numeric, coalesce(nullif(p ->> 'rent', '')::numeric, 0), coalesce(nullif(p ->> 'due_day', '')::int, 1),
          coalesce(nullif(p ->> 'aidat', '')::numeric, 0), coalesce(nullif(p ->> 'deposit', '')::numeric, 0), sd,
          coalesce(nullif(p ->> 'contract_end', '')::date, (sd + interval '1 year')::date))
  returning id into pid;
  o := public.master_org(owner_uid);
  if o.id is not null then
    lim := o.units;
    select count(*) into n from public.properties x where x.org_id = o.id or x.owner_id = owner_uid;
  else
    lim := (public.access_state(owner_uid) ->> 'units')::int;
    select count(*) into n from public.properties x where x.owner_id = owner_uid;
  end if;
  perform public.audit('property.add', pid, jsonb_build_object('owner', owner_uid, 'name', nm));
  return jsonb_build_object('id', pid, 'count', n, 'limit', lim, 'over', lim is not null and n > lim);
end $$;

-- Mevcut master'lar.
do $$
declare m uuid;
begin
  for m in select distinct user_id from public.org_members where is_master loop
    perform public.org_master_landlord(m);
  end loop;
end $$;

-- ===== migration: 20261123144818_malik_aidat_bildirim.sql =====
-- Malike aidat gecikme ve ödendi bildirimi.
-- Aidatı kiracı ödeyen dairede (site_payer = 'kiraci') son ödeme gününden 5 gün geçtiği hâlde ödenmemiş tahakkuk için dairenin
-- uygulamaya bağlı malikine bir kez bildirim gider ("aidat-malik-late-<tahakkuk>"); bildirim tetikleyicisi telefon bildirimini ve
-- e-postayı gönderir. Malike gecikme bildirimi gitmiş tahakkuk ödenince bir kez "ödendi" bildirimi gider.
-- Malik bunu Ayarlar → Bildirimler → "Kiracım aidatı geciktirince" ile kapatır (profiles.settings.malikAidat, varsayılan açık).
-- İlk çalıştırmada eski borçlar için toplu bildirim olmasın diye yalnız son 40 günde geciken tahakkuklar sayılır.
-- Yeni işlev, tetikleyici ve zamanlanmış iş; eski istemciyle uyumlu, yeniden çalıştırılabilir.

create or replace function public.site_malik_late(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  insert into public.notifications (user_id, title, body, url, tag)
  select distinct on (r.user_id, c.id) r.user_id,
         public.unit_label(c.unit_id) || ': kiracı aidatı ödemedi',
         o.name || ' · ' || to_char(to_date(c.month, 'YYYY-MM'), 'MM.YYYY') || ' ' || public.charge_word(c.kind, c.title) || ' '
           || public.fmt_tl(c.amount - case when c.status = 'partial' then c.paid_amount else 0 end)
           || ' henüz ödenmedi; son gün ' || to_char(c.last_day, 'DD.MM.YYYY') || ' idi.',
         '/uygulama/sitem', 'aidat-malik-late-' || c.id
  from (select x.*, coalesce(x.due_on, (date_trunc('month', to_date(x.month, 'YYYY-MM')) + interval '1 month' - interval '1 day')::date) as last_day
          from public.site_charges x where x.status in ('open','partial','rejected')) c
  join public.organizations o on o.id = c.org_id and o.status = 'active' and o.sector = 'site'
  join public.site_residents r on r.unit_id = c.unit_id and r.role = 'malik' and r.user_id is not null
  left join public.profiles pr on pr.id = r.user_id
  where today - c.last_day between 5 and 40
    and public.site_payer(c.unit_id) = 'kiraci'
    and coalesce((pr.settings ->> 'malikAidat')::boolean, true)
    and not exists (select 1 from public.notifications n where n.user_id = r.user_id and n.tag = 'aidat-malik-late-' || c.id)
  on conflict do nothing;
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_malik_late(date) from public, anon, authenticated;

/** Gecikme bildirimi gitmiş tahakkuk ödenince aynı maliklere bir kez "ödendi" bildirimi. */
create or replace function public.site_malik_paid()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status = 'paid' and old.status is distinct from 'paid' then
    insert into public.notifications (user_id, title, body, url, tag)
    select n.user_id, public.unit_label(new.unit_id) || ': aidat ödendi',
           to_char(to_date(new.month, 'YYYY-MM'), 'MM.YYYY') || ' ' || public.charge_word(new.kind, new.title) || ' ödendi.',
           '/uygulama/sitem', 'aidat-malik-paid-' || new.id
    from public.notifications n left join public.profiles pr on pr.id = n.user_id
    where n.tag = 'aidat-malik-late-' || new.id
      and coalesce((pr.settings ->> 'malikAidat')::boolean, true)
      and not exists (select 1 from public.notifications m where m.user_id = n.user_id and m.tag = 'aidat-malik-paid-' || new.id)
    on conflict do nothing;
  end if;
  return null;
end $$;
revoke execute on function public.site_malik_paid() from public, anon, authenticated;
drop trigger if exists site_malik_paid on public.site_charges;
create trigger site_malik_paid after update of status on public.site_charges
  for each row execute function public.site_malik_paid();

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-site-malik';
    perform cron.schedule('anahtar-site-malik', '7 6 * * *', 'select public.site_malik_late()');
  end if;
end $$;

-- ===== migration: 20261124193935_kurumsal_odeme.sql =====
-- Kurumsal ödeme: yönetici panelinde banka hesapları, "Paket ver"de Havale/EFT ve Sanal POS ile ödeme isteği.
-- pay_accounts: anahtar'ın banka hesapları (yalnız yönetici okur/yazar). corp_payments: ödeme istekleri; ödeme alınınca paket tanımlanır.
-- Havale/EFT isteği müşterinin e-postasına tutar, banka bilgisi ve açıklama koduyla gider (mail_outbox 'havale_bilgi').
-- Sanal POS: ödeme bağlantısı "pos" Edge Function'ında sağlayıcıdan (Moka) alınır; ödeme onayı yalnız sunucudan pay_confirm ile işlenir.
-- Paket tanımlama gövdesi grant_plan'a taşındı (yetki denetimsiz iç işlev); admin_set_plan yetkiyi denetleyip onu çağırır (davranış aynı).
-- 7 gün içinde ödenmeyen istek için yöneticilere bir kez hatırlatma. Yeni tablolar ve işlevler; eski istemciyle uyumlu, yeniden çalıştırılabilir.

create table if not exists public.pay_accounts (
  id         uuid primary key default gen_random_uuid(),
  bank       text not null check (length(btrim(bank)) between 2 and 80),
  holder     text not null check (length(btrim(holder)) between 2 and 120),
  iban       text not null check (iban ~ '^TR[0-9]{24}$'),
  note       text not null default '' check (length(note) <= 300),
  is_default boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.pay_accounts enable row level security;
drop policy if exists pay_accounts_admin on public.pay_accounts;
create policy pay_accounts_admin on public.pay_accounts for all to authenticated using (public.is_admin()) with check (public.is_admin());
grant select, insert, update, delete on public.pay_accounts to authenticated;
create unique index if not exists pay_accounts_one_default on public.pay_accounts (is_default) where is_default;

create table if not exists public.corp_payments (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null references public.profiles(id) on delete cascade,
  method       text not null check (method in ('havale','pos')),
  plan         text not null check (plan in ('tek','bes','kurumsal')),
  units        int not null check (units >= 1),
  sector       text,
  until        timestamptz,
  amount       numeric not null check (amount > 0),
  ref          text not null unique default ('ANH-' || upper(substr(md5(gen_random_uuid()::text), 1, 6))),
  status       text not null default 'pending' check (status in ('pending','paid','cancelled')),
  account      jsonb,
  provider     text,
  provider_ref text,
  pay_url      text,
  why          text not null default '',
  created_by   uuid references public.profiles(id) on delete set null,
  created_at   timestamptz not null default now(),
  paid_at      timestamptz
);
create index if not exists corp_payments_user on public.corp_payments (user_id);
alter table public.corp_payments enable row level security;
drop policy if exists corp_payments_admin_read on public.corp_payments;
create policy corp_payments_admin_read on public.corp_payments for select to authenticated using (public.is_admin());
grant select on public.corp_payments to authenticated;

alter table public.mail_outbox drop constraint if exists mail_outbox_kind_check;
alter table public.mail_outbox add constraint mail_outbox_kind_check
  check (kind in ('account_deleted', 'plan_choice', 'org_master_invite', 'investor_report', 'admin_message', 'havale_bilgi'));

/** Paketi tanımlar (yetki denetimsiz iç işlev: admin_set_plan ve pay_confirm çağırır). */
create or replace function public.grant_plan(uid uuid, plan text, until timestamptz, why text, unit_count int default null, sec text default null)
returns void language plpgsql security definer set search_path = public as $$
declare pid text; nm text; gone int; msg text;
begin
  if coalesce(plan, '') = '' then
    delete from public.subscriptions where user_id = uid and store = 'admin';
    get diagnostics gone = row_count;
    if gone > 0 then
      insert into public.notifications (user_id, title, body, url, tag)
      values (uid, 'Paketin kaldırıldı', 'Hesabına tanımlanan paket kaldırıldı. Sorun olduğunu düşünüyorsan info@anahtar.io adresine yazabilirsin.',
              '/uygulama/ayarlar', 'bill-planoff-' || floor(extract(epoch from clock_timestamp()))::text)
      on conflict do nothing;
    end if;
  elsif plan not in ('tek','bes','kurumsal') then
    raise exception 'Geçersiz paket' using errcode = '22023';
  else
    if plan in ('tek','bes') then
      if unit_count is null or unit_count < 1 or unit_count > 9 then
        raise exception 'Mülk adedi 1-9 olmalı' using errcode = '22023';
      end if;
      sec := null;
      pid := plan || '_' || unit_count || '_aylik';
    else
      if unit_count is null or unit_count < 1 or unit_count > 1000000 then
        raise exception 'Mülk adedi gerekli' using errcode = '22023';
      end if;
      if sec is null or sec not in ('site','avm','gyo','depo','emlak','family','diger') then
        raise exception 'Sektör gerekli' using errcode = '22023';
      end if;
      pid := 'kurumsal';
    end if;
    insert into public.subscriptions (user_id, entitlement, product_id, store, expires_at, active, will_renew, units, sector, updated_at)
    values (uid, 'pro', pid, 'admin', until, true, false, unit_count, sec, now())
    on conflict (user_id) do update set product_id = excluded.product_id, store = 'admin', expires_at = excluded.expires_at,
      active = true, will_renew = false, billing_issue = false, units = excluded.units, sector = excluded.sector, updated_at = now();
    nm := case plan when 'tek' then 'Başlangıç' when 'bes' then 'Profesyonel' else 'Kurumsal' end;
    msg := 'Hesabına ' || nm || ' paketi tanımlandı · ' || unit_count || ' mülk'
              || case when until is null then ' · süresiz' else ' · bitiş ' || to_char(until at time zone 'Europe/Istanbul', 'DD.MM.YYYY') end || '.';
    -- Aynı paket kısa sürede yeniden tanımlanırsa (çift tıklama, tekrar deneme) aynı bildirim ikinci kez eklenmez.
    if not exists (select 1 from public.notifications where user_id = uid and title = 'Paketin tanımlandı' and body = msg
                   and created_at > now() - interval '10 minutes') then
    insert into public.notifications (user_id, title, body, url, tag)
    values (uid, 'Paketin tanımlandı',
            msg,
            '/uygulama/ayarlar', 'bill-plan-' || floor(extract(epoch from clock_timestamp()))::text || '-' || substr(md5(msg), 1, 6))
    on conflict do nothing;
    end if;
  end if;
  perform public.audit('plan.set', uid::text, jsonb_build_object('plan', nullif(plan, ''), 'until', until, 'reason', why,
    'units', unit_count, 'sector', sec));
end $$;
revoke execute on function public.grant_plan(uuid, text, timestamptz, text, int, text) from public, anon, authenticated;

create or replace function public.admin_set_plan(uid uuid, plan text, until timestamptz, why text, unit_count int default null, sec text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  perform public.grant_plan(uid, plan, until, why, unit_count, sec);
end $$;
grant execute on function public.admin_set_plan(uuid, text, timestamptz, text, int, text) to authenticated;

/** Yönetici: ödeme isteği. p: {method: 'havale'|'pos', plan, units, sector?, until?, amount, account_id?, why}.
    Havale: seçilen (yoksa varsayılan) hesabın bilgisi istekte saklanır, müşteriye e-posta kuyruğa girer.
    Döner: {id, ref, email, phone, account}. Sanal POS bağlantısını "pos" fonksiyonu ekler. */
create or replace function public.admin_pay_request(uid uuid, p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  m text := p ->> 'method'; pl text := p ->> 'plan'; n int := nullif(p ->> 'units', '')::int; sec text := nullif(p ->> 'sector', '');
  amt numeric := nullif(p ->> 'amount', '')::numeric; til timestamptz := nullif(p ->> 'until', '')::timestamptz;
  acc public.pay_accounts; r public.corp_payments; mail text; ph text; nm text;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if m is null or m not in ('havale','pos') then raise exception 'Ödeme yöntemi seç' using errcode = '22023'; end if;
  if pl is null or pl not in ('tek','bes','kurumsal') then raise exception 'Geçersiz paket' using errcode = '22023'; end if;
  if n is null or n < 1 or (pl <> 'kurumsal' and n > 9) then raise exception 'Mülk adedi geçersiz' using errcode = '22023'; end if;
  if pl = 'kurumsal' and (sec is null or sec not in ('site','avm','gyo','depo','emlak','family','diger')) then raise exception 'Sektör gerekli' using errcode = '22023'; end if;
  if amt is null or amt <= 0 then raise exception 'Tutarı yaz' using errcode = '22023'; end if;
  if length(btrim(coalesce(p ->> 'why', ''))) = 0 then raise exception 'Gerekçe yaz' using errcode = '22023'; end if;
  select lower(email) into mail from auth.users where id = uid;
  if mail is null then raise exception 'Hesap bulunamadı' using errcode = 'P0002'; end if;
  select phone, name into ph, nm from public.profiles where id = uid;
  if m = 'havale' then
    select * into acc from public.pay_accounts where id = nullif(p ->> 'account_id', '')::uuid;
    if acc.id is null then select * into acc from public.pay_accounts where is_default; end if;
    if acc.id is null then select * into acc from public.pay_accounts order by created_at limit 1; end if;
    if acc.id is null then raise exception 'Önce Ödeme ayarlarından banka hesabı ekle' using errcode = '22023'; end if;
  end if;
  insert into public.corp_payments (user_id, method, plan, units, sector, until, amount, account, why, created_by)
  values (uid, m, pl, n, case when pl = 'kurumsal' then sec end, til, round(amt, 2),
          case when m = 'havale' then jsonb_build_object('bank', acc.bank, 'holder', acc.holder, 'iban', acc.iban, 'note', acc.note) end,
          btrim(p ->> 'why'), auth.uid())
  returning * into r;
  if m = 'havale' then
    insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
    values ('havale_bilgi', mail, 'tr', jsonb_build_object('name', nm, 'plan', pl, 'units', n, 'amount', r.amount, 'ref', r.ref,
            'until', til, 'bank', acc.bank, 'holder', acc.holder, 'iban', acc.iban, 'note', acc.note), 'havale-' || r.ref)
    on conflict do nothing;
  end if;
  perform public.audit('pay.request', uid::text, jsonb_build_object('ref', r.ref, 'method', m, 'plan', pl, 'units', n, 'amount', r.amount));
  return jsonb_build_object('id', r.id, 'ref', r.ref, 'email', mail, 'phone', coalesce(ph, ''), 'name', coalesce(nm, ''), 'account', r.account);
end $$;
grant execute on function public.admin_pay_request(uuid, jsonb) to authenticated;

/** İç işlev: ödeme alındı. Bekleyen isteği ödendi yapar ve paketi tanımlar (aynı istek ikinci kez işlenmez). */
create or replace function public.pay_confirm(pref text, provider_ref text default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare r public.corp_payments;
begin
  select * into r from public.corp_payments where ref = pref for update;
  if r.id is null or r.status <> 'pending' then return false; end if;
  update public.corp_payments set status = 'paid', paid_at = now(), provider_ref = coalesce(pay_confirm.provider_ref, corp_payments.provider_ref) where id = r.id;
  perform public.grant_plan(r.user_id, r.plan, r.until, 'Ödeme ' || r.ref || ' (' || r.method || ')', r.units, r.sector);
  return true;
end $$;
revoke execute on function public.pay_confirm(text, text) from public, anon, authenticated;

/** Yönetici: ödeme alındı (havale) ya da iptal. */
create or replace function public.admin_pay_set(pid uuid, st text)
returns void language plpgsql security definer set search_path = public as $$
declare r public.corp_payments;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  select * into r from public.corp_payments where id = pid;
  if r.id is null then raise exception 'Ödeme bulunamadı' using errcode = 'P0002'; end if;
  if r.status <> 'pending' then raise exception 'Bu ödeme zaten sonuçlandı' using errcode = '22023'; end if;
  if st = 'paid' then perform public.pay_confirm(r.ref);
  elsif st = 'cancelled' then update public.corp_payments set status = 'cancelled' where id = pid;
  else raise exception 'Geçersiz durum' using errcode = '22023'; end if;
  perform public.audit('pay.' || st, r.user_id::text, jsonb_build_object('ref', r.ref));
end $$;
grant execute on function public.admin_pay_set(uuid, text) to authenticated;

/** İç işlev ("pos" fonksiyonu): sağlayıcıdan alınan ödeme bağlantısını isteğe yazar. */
create or replace function public.pay_set_link(pid uuid, prov text, url text, pref text default null)
returns void language sql security definer set search_path = public as $$
  update public.corp_payments set provider = prov, pay_url = url, provider_ref = coalesce(pref, provider_ref) where id = pid and method = 'pos' and status = 'pending'
$$;
revoke execute on function public.pay_set_link(uuid, text, text, text) from public, anon, authenticated;

/** 7 gün içinde ödenmeyen istek için yöneticilere bir kez hatırlatma. */
create or replace function public.pay_reminders()
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  insert into public.notifications (user_id, title, body, url, tag)
  select a.user_id, 'Ödeme bekleniyor: ' || c.ref,
         coalesce(nullif(p.name, ''), 'Müşteri') || ' · ' || public.fmt_tl(c.amount) || ' · ' || case c.method when 'havale' then 'Havale/EFT' else 'Sanal POS' end
           || ' · 7 gündür ödenmedi.', '/admin', 'corp-pay-' || c.id
  from public.corp_payments c join public.profiles p on p.id = c.user_id cross join public.admins a
  where c.status = 'pending' and c.created_at < now() - interval '7 days'
    and not exists (select 1 from public.notifications n where n.user_id = a.user_id and n.tag = 'corp-pay-' || c.id)
  on conflict do nothing;
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.pay_reminders() from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-pay-reminders';
    perform cron.schedule('anahtar-pay-reminders', '30 6 * * *', 'select public.pay_reminders()');
  end if;
end $$;

-- ===== migration: 20261124195056_malik_aidat_ozet.sql =====
-- Maliklere aylık aidat özeti e-postası.
-- Her ayın 1'inde (07:00 UTC = 10:00 İstanbul), uygulamaya bağlı ve sitelerde en az 2 dairesi olan maliklere tek e-posta:
-- daire daire geçen ayın aidat durumu (ödendi / kısmi / ödenmedi / tahakkuk yok), kim ödüyor ve dairenin toplam ödenmemiş borcu.
-- Malik Ayarlar → Bildirimler → "Aylık aidat özeti" ile kapatır (profiles.settings.malikOzet, varsayılan açık).
-- E-posta mail_outbox ('aidat_ozet') üzerinden mail-send fonksiyonuyla gider; aynı ay için ikinci kez kuyruğa girmez.
-- Yeni işlev ve zamanlanmış iş; eski istemciyle uyumlu, yeniden çalıştırılabilir.

alter table public.mail_outbox drop constraint if exists mail_outbox_kind_check;
alter table public.mail_outbox add constraint mail_outbox_kind_check
  check (kind in ('account_deleted', 'plan_choice', 'org_master_invite', 'investor_report', 'admin_message', 'havale_bilgi', 'aidat_ozet'));

create or replace function public.site_malik_summary(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare m text := to_char(today - interval '1 month', 'YYYY-MM'); n int;
begin
  with mine as (
    select r.user_id, r.unit_id, u.org_id, o.name as org, public.unit_label(u.id) as lbl, public.site_payer(u.id) as payer
    from public.site_residents r join public.site_units u on u.id = r.unit_id
    join public.organizations o on o.id = u.org_id and o.status = 'active' and o.sector = 'site'
    where r.role = 'malik' and r.user_id is not null
  ), many as (
    select user_id from mine group by user_id having count(distinct unit_id) >= 2
  ), rows as (
    select x.user_id, jsonb_build_object('org', x.org, 'unit', x.lbl, 'payer', x.payer,
             'status', coalesce((select case when bool_and(c.status = 'paid') then 'paid' when bool_or(c.status in ('paid','partial')) then 'partial' else 'open' end
                                 from public.site_charges c where c.unit_id = x.unit_id and c.month = m), 'none'),
             'due', coalesce((select sum(c.amount - case when c.status = 'partial' then c.paid_amount else 0 end)
                              from public.site_charges c where c.unit_id = x.unit_id and c.status in ('open','partial','rejected')), 0)) as j,
           x.org, x.lbl
    from mine x join many y on y.user_id = x.user_id
  )
  insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
  select 'aidat_ozet', au.email, coalesce(nullif(p.settings ->> 'lang', ''), 'tr'),
         jsonb_build_object('name', p.name, 'month', m, 'units', jsonb_agg(r.j order by r.org, r.lbl)),
         'aidat-ozet-' || r.user_id || '-' || m
  from rows r join public.profiles p on p.id = r.user_id join auth.users au on au.id = r.user_id
  where coalesce((p.settings ->> 'malikOzet')::boolean, true) and au.email is not null
  group by r.user_id, au.email, p.name, p.settings
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $$;
revoke execute on function public.site_malik_summary(date) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-site-malik-ozet';
    perform cron.schedule('anahtar-site-malik-ozet', '0 7 1 * *', 'select public.site_malik_summary()');
  end if;
end $$;

-- ===== migration: 20261124221647_kurumsal_adet.sql =====
-- Kurumsal paketin mülk adedi sınır olarak uygulanır.
-- Sorun: yönetici panelinden "Paket ver → Kurumsal · N mülk" (ücretsiz, Havale/EFT ya da Sanal POS ile) tanımlanan pakette adet
-- subscriptions.units'e yazılıyor ama erişim durumu (access_state) bunu okumuyordu: kurumsal paketin varsayılan sınırı olmadığı için
-- hesap sınırsız mülk ekleyebiliyordu. Artık adet sınırdır; mülk ekleme tetikleyicisi (guard_unit_limit) bunu uygular.
-- Sınırın üstünde zaten mülkü olan hesapta kayıt silinmez; yalnız yeni ekleme durur. Kurum (organizasyon) sınırı değişmedi.
-- Eski istemciyle uyumlu, yeniden çalıştırılabilir.

create or replace function public.access_state(uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  p public.profiles;
  s public.subscriptions;
  o public.organizations;
  subscribed boolean;
  trial_end timestamptz;
  plan text;
  cf timestamptz := public.card_trial_from();
  card boolean;
  started timestamptz;
begin
  select * into p from public.profiles where id = uid;
  if p.id is null then return jsonb_build_object('access', false); end if;
  select * into s from public.subscriptions where user_id = uid;
  -- Deneme başlangıcı: hesap sonradan mülk sahibi olduysa o an (landlord_since), değilse hesabın açılışı.
  started := coalesce(p.landlord_since, p.created_at);
  o := public.master_org(uid);
  subscribed := s.user_id is not null and s.active and (s.expires_at is null or s.expires_at > now());
  -- Kartlı deneme: kesimden sonra açılan hesapların uygulama içi denemesi yoktur.
  card := cf is not null and started >= cf;
  trial_end := case when card then null else started + make_interval(days => public.trial_days() + coalesce(p.extra_trial_days, 0)) end;
  plan := case when o.id is not null then 'kurumsal' when subscribed then public.plan_of(s.product_id)
                when coalesce(now() < trial_end, false) then 'trial' else null end;
  return jsonb_build_object(
    'role', p.role,
    'access', p.role in ('tenant','team') or subscribed or coalesce(now() < trial_end, false)
              or exists (select 1 from public.org_members m join public.organizations x on x.id = m.org_id
                         where m.user_id = uid and x.status = 'active' and (x.contract_until is null or x.contract_until >= current_date)),
    'subscribed', subscribed,
    'inTrial', not subscribed and coalesce(now() < trial_end, false),
    'trialEnds', trial_end,
    'trialDays', public.trial_days(),
    'cardTrial', card,
    'plan', plan,
    'units', case when o.id is not null then o.units
                  when subscribed and public.product_units(s.product_id) is not null then public.product_units(s.product_id)
                  -- Yönetici panelinden "Kurumsal · N mülk" olarak tanımlanan paket (Paket ver / Havale / Sanal POS): adet sınırdır.
                  when subscribed and s.product_id = 'kurumsal' and s.units is not null then s.units
                  else public.plan_units(plan) end,
    'org', o.id,
    'trialPeriod', coalesce(subscribed and s.period_type in ('trial','intro'), false),
    'expiresAt', s.expires_at,
    'store', s.store,
    'productId', s.product_id,
    'willRenew', coalesce(s.will_renew, false),
    'billingIssue', coalesce(s.billing_issue, false)
  );
end $$;

-- ===== migration: 20261124221843_kurum_sektor_sayac.sql =====
-- Kurum sözleşmesi sektöre göre sayılır; portföy sektörlerinde birim eklemeye sunucu sınırı.
-- Sorun (GYO incelemesi): kurumun master'ının KİŞİSEL mülkleri (Mülk sahibi tarafı) her sektörde kurumun sözleşmesine bağlıydı;
-- GYO, AVM, depo ve site kurumlarının portföyü ise birimlerde (site_units) duruyor ve birimlerde sunucu sınırı yoktu. Ekranda
-- kurumsal müşteriye "Ücretsiz deneme · 500 mülk" ve mağaza satın alması çıkıyordu.
-- Kural:
--  * GYO, AVM, depo, site (portföy sektörleri): sözleşme adedi BİRİMLERİ sayar (site_units; yönetici dışında aşılamaz).
--    Master'ın kişisel mülkleri kendi kişisel paketine tabidir (deneme / Başlangıç / Profesyonel); kurum üyeliği erişimi sürdürür.
--  * Emlak ofisi, aile ofisi, diğer: sözleşme adedi master'ın mülklerini sayar (bugünkü gibi); kişisel deneme gösterilmez.
-- master_org yalnız mülkleri kurum sözleşmesinde olan kurumları döndürür; access_state, guard_unit_limit ve admin_add_property
-- bunun üzerinden doğru sınırı kullanır. Mevcut kayıtlar silinmez. Eski istemciyle uyumlu, yeniden çalıştırılabilir.

/** Hesabın mülklerini sözleşmesine bağlayan kurum: master'ı olduğu, etkin, sözleşmesi süren ve portföyü mülklerde olan
    (emlak ofisi, aile ofisi, diğer) kurum. GYO, AVM, depo ve site kurumlarının portföyü birimlerdedir; burada sayılmaz. */
create or replace function public.master_org(uid uuid)
returns public.organizations language sql stable security definer set search_path = public as $$
  select o.* from public.organizations o join public.org_members m on m.org_id = o.id
   where m.user_id = uid and m.is_master and o.status = 'active' and (o.contract_until is null or o.contract_until >= current_date)
     and o.sector not in ('site','avm','depo','gyo')
   order by o.created_at limit 1
$$;

create or replace function public.access_state(uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  p public.profiles;
  s public.subscriptions;
  o public.organizations;
  subscribed boolean;
  trial_end timestamptz;
  plan text;
  cf timestamptz := public.card_trial_from();
  card boolean;
  started timestamptz;
begin
  select * into p from public.profiles where id = uid;
  if p.id is null then return jsonb_build_object('access', false); end if;
  select * into s from public.subscriptions where user_id = uid;
  -- Deneme başlangıcı: hesap sonradan mülk sahibi olduysa o an (landlord_since), değilse hesabın açılışı.
  started := coalesce(p.landlord_since, p.created_at);
  o := public.master_org(uid);
  subscribed := s.user_id is not null and s.active and (s.expires_at is null or s.expires_at > now());
  -- Kartlı deneme: kesimden sonra açılan hesapların uygulama içi denemesi yoktur.
  card := cf is not null and started >= cf;
  trial_end := case when card then null else started + make_interval(days => public.trial_days() + coalesce(p.extra_trial_days, 0)) end;
  plan := case when o.id is not null then 'kurumsal' when subscribed then public.plan_of(s.product_id)
                when coalesce(now() < trial_end, false) then 'trial' else null end;
  return jsonb_build_object(
    'role', p.role,
    'access', p.role in ('tenant','team') or subscribed or coalesce(now() < trial_end, false)
              or exists (select 1 from public.org_members m join public.organizations x on x.id = m.org_id
                         where m.user_id = uid and x.status = 'active' and (x.contract_until is null or x.contract_until >= current_date)),
    'subscribed', subscribed,
    -- Portföyü kurumun sözleşmesinde olan hesapta (emlak ofisi, aile ofisi, diğer) kişisel deneme yoktur.
    'inTrial', o.id is null and not subscribed and coalesce(now() < trial_end, false),
    'trialEnds', case when o.id is null then trial_end end,
    'trialDays', public.trial_days(),
    'cardTrial', card,
    'plan', plan,
    'units', case when o.id is not null then o.units
                  when subscribed and public.product_units(s.product_id) is not null then public.product_units(s.product_id)
                  -- Yönetici panelinden "Kurumsal · N mülk" olarak tanımlanan paket (Paket ver / Havale / Sanal POS): adet sınırdır.
                  when subscribed and s.product_id = 'kurumsal' and s.units is not null then s.units
                  else public.plan_units(plan) end,
    'org', o.id,
    'orgName', o.name,
    'orgUntil', o.contract_until,
    'orgUsed', case when o.id is not null then (select count(*) from public.properties x where x.org_id = o.id or x.owner_id = uid) end,
    'trialPeriod', coalesce(subscribed and s.period_type in ('trial','intro'), false),
    'expiresAt', s.expires_at,
    'store', s.store,
    'productId', s.product_id,
    'willRenew', coalesce(s.will_renew, false),
    'billingIssue', coalesce(s.billing_issue, false)
  );
end $$;

/** Portföy kurumlarında birim sayısı sözleşme adedini aşamaz (anahtar yöneticisi ve sunucu işleri aşabilir; ekran uyarır). */
create or replace function public.guard_site_unit_limit()
returns trigger language plpgsql security definer set search_path = public as $$
declare lim int; n int;
begin
  if auth.uid() is null or public.is_admin() then return new; end if;
  select units into lim from public.organizations where id = new.org_id;
  if lim is not null then
    select count(*) into n from public.site_units where org_id = new.org_id;
    if n >= lim then raise exception 'Sözleşme sınırı: en fazla % birim', lim using errcode = 'EV403'; end if;
  end if;
  return new;
end $$;
revoke execute on function public.guard_site_unit_limit() from public, anon, authenticated;
drop trigger if exists guard_site_unit_limit on public.site_units;
create trigger guard_site_unit_limit before insert on public.site_units for each row execute function public.guard_site_unit_limit();

-- ===== migration: 20261125181424_portfoy_master_rol.sql =====
-- Portföy kurumu (site, GYO, AVM, depo) master'ı otomatik mülk sahibi yapılmaz.
-- Sorun: master atanınca hesap mülk sahibine çevriliyordu (org_master_landlord). Site/GYO/AVM/depo kurumlarının portföyü birimlerde
-- olduğundan buna gerek yok; çevrilen hesapta boş bir "Mülk sahibi · Deneme" rolü çıkıyor, kişisel deneme boşuna başlıyordu.
-- 1. Master tetikleyicisi yalnız emlak ofisi, aile ofisi ve diğer kurumlarda mülk sahibine çevirir.
-- 2. admin_org_set_master: kiracı/ekip denetimi yalnız bu sektörlerde (portföy sektöründe her hesap master olabilir).
-- 3. add_landlord_role: kimsenin ekibinde olmayan ekip hesabı (ör. davetle açılmış site yöneticisi) "Rol ekle → Mülk sahibi" yapabilir.
-- 4. Mevcut hesaplar: yalnız portföy kurumunda master olan, hiç mülkü, mülk sahipliği, aboneliği olmayan ve emlak/aile/diğer kurumunda
--    master olmayan "mülk sahibi" hesapları eski rolüne döner (sitede/evde kiracı ya da sakin kaydı varsa kiracı, yoksa ekip);
--    deneme başlangıcı silinir (kişi sonradan mülk sahibi olursa deneme o an başlar). Kayıt silinmez.
-- Eski istemciyle uyumlu, yeniden çalıştırılabilir.

create or replace function public.org_master_trigger()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.is_master and (select sector from public.organizations where id = new.org_id) not in ('site','avm','depo','gyo') then
    perform public.org_master_landlord(new.user_id);
  end if;
  return null;
end $$;

create or replace function public.admin_org_set_master(oid uuid, mail text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  uid uuid;
  c text;
  oname text;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  select name into oname from public.organizations where id = oid;
  if not found then raise exception 'Kurum bulunamadı' using errcode = 'P0002'; end if;
  mail := lower(btrim(coalesce(mail, '')));
  if mail !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Geçerli bir e-posta adresi yaz.' using errcode = '22023'; end if;
  select id into uid from auth.users where lower(email) = mail;
  if uid is not null and exists (select 1 from public.profiles where id = uid) then
    -- Master mülk sahibi hesabı olmalı (kurumun mülkleri onun hesabına eklenir). Çevrilemeyecek hesap atanmaz:
    -- başka bir mülk sahibinin ekibindeki ekip hesabı ve bir eve kiracı olarak bağlı kiracı hesabı.
    -- Portföy sektörlerinde (site, GYO, AVM, depo) master mülk sahibi olmak zorunda değil: denetim yalnız diğer sektörlerde.
    if (select sector from public.organizations where id = oid) not in ('site','avm','depo','gyo')
       and exists (select 1 from public.profiles where id = uid and role = 'team') and exists (select 1 from public.team_members where member_id = uid) then
      raise exception 'Bu hesap başka bir mülk sahibinin ekibinde; kurum yöneticisi için mülk sahibi hesabı gerekir.' using errcode = '22023';
    end if;
    if (select sector from public.organizations where id = oid) not in ('site','avm','depo','gyo')
       and exists (select 1 from public.profiles where id = uid and role = 'tenant') and exists (select 1 from public.memberships m where m.user_id = uid and m.role = 'tenant') then
      raise exception 'Bu hesap bir eve kiracı olarak bağlı; kurum yöneticisi için mülk sahibi hesabı gerekir.' using errcode = '22023';
    end if;
    update public.org_members set is_master = false where org_id = oid and is_master and user_id <> uid;
    insert into public.org_members (org_id, user_id, role_id, is_master) values (oid, uid, null, true)
    on conflict (org_id, user_id) do update set is_master = true, role_id = null;
    perform public.audit('org.master', oid::text, jsonb_build_object('user', uid, 'email', mail));
    insert into public.notifications (user_id, title, body, url, tag)
    values (uid, 'Kurum yöneticisi olarak atandın',
            oname || ' kurumunun yöneticisi oldun. Panelinden ekibi, kişileri ve ayarları yönetebilirsin.',
            '/uygulama', 'acct-org-' || floor(extract(epoch from clock_timestamp()))::text)
    on conflict do nothing;
    return jsonb_build_object('status', 'set', 'user', uid);
  end if;
  delete from public.org_invites where org_id = oid and master and accepted_by is null;
  insert into public.org_invites (org_id, master, email) values (oid, true, mail) returning code into c;
  perform public.audit('org.master_invite', oid::text, jsonb_build_object('email', mail));
  insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
  values ('org_master_invite', mail, 'tr', jsonb_build_object('org', oname, 'code', c), c)
  on conflict do nothing;
  return jsonb_build_object('status', 'invited', 'code', c);
end $$;

create or replace function public.add_landlord_role()
returns text language plpgsql security definer set search_path = public as $$
declare p public.profiles;
begin
  select * into p from public.profiles where id = auth.uid();
  if p.id is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.is_banned() then raise exception 'Hesap askıya alındı' using errcode = '42501'; end if;
  if p.role = 'landlord' then return 'landlord'; end if;
  if p.role = 'team' and exists (select 1 from public.team_members t where t.member_id = p.id) then raise exception 'Ekip hesabı mülk sahibi hesabına dönüştürülemez' using errcode = '22023'; end if;
  perform set_config('anahtar.system', '1', true);
  update public.profiles set role = 'landlord', landlord_since = coalesce(landlord_since, now()) where id = p.id;
  perform set_config('anahtar.system', '', true);
  return 'landlord';
end $$;

do $$
begin
  perform set_config('anahtar.system', '1', true);
  update public.profiles p
     set role = case when exists (select 1 from public.memberships m where m.user_id = p.id and m.role = 'tenant')
                       or exists (select 1 from public.site_residents r where r.user_id = p.id) then 'tenant' else 'team' end,
         landlord_since = null
   where p.role = 'landlord'
     and exists (select 1 from public.org_members m join public.organizations o on o.id = m.org_id
                 where m.user_id = p.id and m.is_master and o.sector in ('site','avm','depo','gyo'))
     and not exists (select 1 from public.org_members m join public.organizations o on o.id = m.org_id
                     where m.user_id = p.id and m.is_master and o.sector not in ('site','avm','depo','gyo'))
     and not exists (select 1 from public.properties x where x.owner_id = p.id)
     and not exists (select 1 from public.memberships m where m.user_id = p.id and m.role = 'landlord')
     and not exists (select 1 from public.subscriptions s where s.user_id = p.id);
  perform set_config('anahtar.system', '', true);
end $$;

-- ===== migration: 20261125182716_duzenli_gider_aninda.sql =====
-- Düzenli gider eklendiğinde (ya da yeniden başlatıldığında) bu ayın günü geçtiyse o ayın gideri hemen yazılır.
-- Sorun: düzenli gider yalnız her sabahki işte (site_recurring_run, 06:15 UTC) yazılıyordu; gün içinde eklenen ve ayın günü geçmiş
-- düzenli gider ertesi sabaha kadar "Giderler"de ve kasada görünmüyordu. Aynı ay ikinci kez yazılmaz (last_month).
-- Yeni işlev ve tetikleyici; eski istemciyle uyumlu, yeniden çalıştırılabilir.

/** Tek düzenli gider için bu ayın kaydı (site_recurring_run ile aynı kural, yalnız bu satır). */
create or replace function public.site_recurring_one(rid uuid, today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare m text := to_char(today, 'YYYY-MM'); m0 date := date_trunc('month', today)::date; n int;
begin
  insert into public.site_expenses (org_id, cat, amount, spent_on, note, recurring_id)
  select r.org_id, r.cat, r.amount, m0 + (r.day - 1), r.note, r.id
  from public.site_recurring_expenses r join public.organizations o on o.id = r.org_id and o.status = 'active'
  where r.id = rid and r.active and r.start_month <= m and (r.end_month is null or r.end_month >= m)
    and extract(day from today) >= r.day and coalesce(r.last_month, '') < m
  on conflict do nothing;
  get diagnostics n = row_count;
  if n > 0 then update public.site_recurring_expenses set last_month = m where id = rid; end if;
  return n;
end $$;
revoke execute on function public.site_recurring_one(uuid, date) from public, anon, authenticated;

create or replace function public.site_recurring_now()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.active then perform public.site_recurring_one(new.id); end if;
  return null;
end $$;
revoke execute on function public.site_recurring_now() from public, anon, authenticated;
drop trigger if exists site_recurring_now on public.site_recurring_expenses;
create trigger site_recurring_now after insert or update of active on public.site_recurring_expenses
  for each row execute function public.site_recurring_now();

-- ===== migration: 20261125184321_davet_bilgi_dolu.sql =====
-- Davet bağlantısıyla kayıt formu dolu gelir: davet edenin girdiği ad, e-posta ve telefon.
-- Önceden yalnız davet kodu doluyordu (gizlilik için kişi bilgisi dönülmüyordu). Karar (25 Kasım 2026): kod kullanılmamış ve süresi
-- dolmamışsa davetlinin bilgileri döner; kod kullanıldıktan sonra dönmez. Kod 80 bit, tek kullanımlık, süreli ve başarısız denemeler
-- IP başına sınırlı (invite_throttle). Kalan risk: bağlantı başkasına iletilirse kod kullanılana kadar bilgiler görülebilir.
-- invite_preview (mülk/ekip daveti) ve site_invite_info (site daveti) "invitee" alanı döner; yeni org_invite_info (kurum daveti) e-postayı.
-- Eski istemciyle uyumlu (alan eklenir), yeniden çalıştırılabilir.

create or replace function public.invite_preview(invite_code text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare r jsonb; c text := public.invite_norm(invite_code);
begin
  if public.invite_throttle() then return null; end if;
  select jsonb_build_object('role', i.role, 'scope', i.scope, 'owner', o.name, 'property', p.name, 'valid', true, 'email_bound', btrim(i.email) <> '',
                            'invitee', jsonb_build_object('name', i.name, 'email', i.email, 'phone', i.phone))
    into r
    from public.invites i join public.properties p on p.id = i.property_id join public.profiles o on o.id = i.created_by
   where i.code = c and i.accepted_by is null and i.expires_at > now();
  if r is null then perform public.invite_fail(); end if;
  return r;
end $$;

create or replace function public.site_invite_info(invite_code text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare res jsonb; c text := public.invite_norm(invite_code);
begin
  if public.invite_throttle() then return null; end if;
  select jsonb_build_object('org', o.name, 'sector', o.sector, 'unit', public.unit_label(r.unit_id), 'role', r.role,
                            'name', public.mask_name(r.name), 'email_bound', btrim(r.email) <> '', 'used', false,
                            'invitee', jsonb_build_object('name', r.name, 'email', r.email, 'phone', r.phone))
    into res
    from public.site_residents r join public.organizations o on o.id = r.org_id
   where r.code = c and r.user_id is null;
  if res is null then perform public.invite_fail(); end if;
  return res;
end $$;

/** Kurum daveti ("K" kodu): kurum adı, master daveti mi ve davet edilen e-posta (kullanılmamış ve süresi dolmamışsa). */
create or replace function public.org_invite_info(invite_code text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare res jsonb; c text := public.invite_norm(invite_code);
begin
  if public.invite_throttle() then return null; end if;
  select jsonb_build_object('org', o.name, 'sector', o.sector, 'master', i.master, 'invitee', jsonb_build_object('email', i.email))
    into res
    from public.org_invites i join public.organizations o on o.id = i.org_id
   where i.code = c and i.accepted_by is null and i.expires_at > now();
  if res is null then perform public.invite_fail(); end if;
  return res;
end $$;
revoke execute on function public.org_invite_info(text) from public;
grant execute on function public.org_invite_info(text) to anon, authenticated;

-- ===== migration: 20261126231731_duyurular.sql =====
-- Duyurular: yönetici panelinden (Müşteriler › Duyurular) kullanıcılara uygulama içi kart ya da şerit, telefon bildirimi ve e-posta.
-- announcements: duyuru (tür, görünüm, TR/EN metin, düğme, kitle, kanallar, başlangıç/bitiş, durum). Yalnız yönetici işlevleri yazar.
-- announcement_recipients: gönderimdeki kitle ve olaylar (bildirim kuyruğa alındı, e-posta kuyruğa alındı, gördü, kapattı, tıkladı).
-- Gönderim gruplar halinde: announcement_dispatch dakikada bir en çok 100 bildirim (notifications → push) ve 20 e-posta
-- (mail_outbox 'duyuru' → mail-send) kuyruğa ekler. Bildirimi kapatan (settings.push=false) kişiye telefon bildirimi,
-- duyuru e-postasını kapatan (settings.duyuruMail=false) kişiye e-posta gitmez. Duyuru bildirimi push işlevinde ayrıca bildirim e-postası doğurmaz.
-- 21:00–09:00 (İstanbul) arasında telefon bildirimli gönderim uyarı döner; yönetici onaylarsa (force) yine gönderilir.
-- E-postadaki "Duyuru e-postalarını alma" bağlantısı alıcıya özel jetonla announcement_unsubscribe'ı (girişsiz) çağırır.
-- Tablolara istemci doğrudan erişemez (RLS açık, kural yok); her şey güvenlik tanımlı işlevlerle. Eski istemciyle uyumlu, yeniden çalıştırılabilir.

create table if not exists public.announcements (
  id          bigserial primary key,
  kind        text not null default 'info' check (kind in ('info', 'feature', 'maintenance')),
  view        text not null default 'card' check (view in ('card', 'banner')),
  title       text not null check (length(btrim(title)) between 2 and 120),
  body        text not null default '' check (length(body) <= 2000),
  title_en    text not null default '' check (length(title_en) <= 120),
  body_en     text not null default '' check (length(body_en) <= 2000),
  cta         text not null default '' check (length(cta) <= 40),
  cta_en      text not null default '' check (length(cta_en) <= 40),
  url         text not null default '' check (url = '' or url ~ '^(/uygulama|https://)'),
  audience    jsonb not null default '{}'::jsonb,
  ch_app      boolean not null default true,
  ch_push     boolean not null default false,
  ch_email    boolean not null default false,
  starts_at   timestamptz,
  ends_at     timestamptz,
  status      text not null default 'draft' check (status in ('draft', 'scheduled', 'sending', 'sent', 'cancelled')),
  recipients  int not null default 0,
  created_by  uuid references public.profiles(id) on delete set null,
  created_at  timestamptz not null default now(),
  sent_at     timestamptz,
  check (ch_app or ch_push or ch_email),
  check (ends_at is null or starts_at is null or ends_at > starts_at)
);
alter table public.announcements enable row level security;
revoke all on public.announcements from anon, authenticated;
revoke all on sequence public.announcements_id_seq from anon, authenticated;

create table if not exists public.announcement_recipients (
  announcement_id bigint not null references public.announcements(id) on delete cascade,
  user_id         uuid not null references public.profiles(id) on delete cascade,
  token           uuid not null default gen_random_uuid() unique,
  test            boolean not null default false,
  push_at         timestamptz,
  push_skip       boolean not null default false,
  mail_at         timestamptz,
  mail_skip       boolean not null default false,
  seen_at         timestamptz,
  dismissed_at    timestamptz,
  clicked_at      timestamptz,
  primary key (announcement_id, user_id)
);
create index if not exists announcement_recipients_user on public.announcement_recipients (user_id);
alter table public.announcement_recipients enable row level security;
revoke all on public.announcement_recipients from anon, authenticated;

alter table public.mail_outbox drop constraint if exists mail_outbox_kind_check;
alter table public.mail_outbox add constraint mail_outbox_kind_check
  check (kind in ('account_deleted', 'plan_choice', 'org_master_invite', 'investor_report', 'admin_message', 'havale_bilgi', 'aidat_ozet', 'duyuru'));

-- ---- Kitle ----------------------------------------------------------------------------------------------------------
-- aud: {roles: [landlord|tenant|resident|org|team], paid: all|paid|free, sectors: [...], platform: all|ios|android|web, lang: all|tr|en}
-- Boş liste ya da 'all' = filtre yok. Askıya alınmış hesaplar dahil edilmez.
create or replace function public.announcement_audience(aud jsonb)
returns setof uuid language plpgsql stable security definer set search_path = public as $$
begin
  return query
  with a as (
    select coalesce(array(select jsonb_array_elements_text(coalesce(aud -> 'roles', '[]'::jsonb))), '{}') as roles,
           coalesce(nullif(aud ->> 'paid', ''), 'all') as paid,
           coalesce(array(select jsonb_array_elements_text(coalesce(aud -> 'sectors', '[]'::jsonb))), '{}') as sectors,
           coalesce(nullif(aud ->> 'platform', ''), 'all') as platform,
           coalesce(nullif(aud ->> 'lang', ''), 'all') as lang
  )
  select p.id from public.profiles p cross join a
  join auth.users u on u.id = p.id
  where (u.banned_until is null or u.banned_until < now())
    and (cardinality(a.roles) = 0
      or ('landlord' = any(a.roles) and p.role = 'landlord')
      or ('tenant' = any(a.roles) and exists (select 1 from public.memberships m where m.user_id = p.id and m.role = 'tenant'))
      or ('resident' = any(a.roles) and exists (select 1 from public.site_residents r where r.user_id = p.id))
      or ('org' = any(a.roles) and exists (select 1 from public.org_members o where o.user_id = p.id))
      or ('team' = any(a.roles) and exists (select 1 from public.team_members t where t.member_id = p.id)))
    and (a.paid = 'all'
      or (a.paid = 'paid') = exists (select 1 from public.subscriptions s where s.user_id = p.id and s.active
                                       and (s.expires_at is null or s.expires_at > now())))
    and (cardinality(a.sectors) = 0
      or exists (select 1 from public.org_members o join public.organizations g on g.id = o.org_id
                  where o.user_id = p.id and g.sector = any(a.sectors))
      or exists (select 1 from public.site_residents r join public.organizations g on g.id = r.org_id
                  where r.user_id = p.id and g.sector = any(a.sectors)))
    and (a.platform = 'all'
      or (a.platform in ('ios', 'android') and exists (select 1 from public.device_tokens d where d.user_id = p.id and d.platform = a.platform))
      or (a.platform = 'web' and not exists (select 1 from public.device_tokens d where d.user_id = p.id)))
    and (a.lang = 'all' or (case when p.lang = 'en' then 'en' else 'tr' end) = a.lang);
end $$;
revoke execute on function public.announcement_audience(jsonb) from public, anon, authenticated;

/** 21:00–09:00 (İstanbul) arası mı? */
create or replace function public.announcement_quiet(at timestamptz default now())
returns boolean language sql stable set search_path = public as $$
  select extract(hour from at at time zone 'Europe/Istanbul') >= 21 or extract(hour from at at time zone 'Europe/Istanbul') < 9
$$;

-- ---- Yönetici işlevleri -----------------------------------------------------------------------------------------------
/** Taslağı kaydeder (yeni ya da taslak/zamanlanmış güncelleme); kimliği döner. */
create or replace function public.admin_announcement_save(p jsonb)
returns bigint language plpgsql security definer set search_path = public as $$
declare aid bigint := nullif(p ->> 'id', '')::bigint; st text;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if aid is not null then
    select status into st from public.announcements where id = aid;
    if st is null then raise exception 'Duyuru bulunamadı' using errcode = 'P0002'; end if;
    if st not in ('draft', 'scheduled') then raise exception 'Gönderilmiş duyuru değiştirilemez' using errcode = '22023'; end if;
    update public.announcements set
      kind = coalesce(p ->> 'kind', 'info'), view = coalesce(p ->> 'view', 'card'),
      title = btrim(coalesce(p ->> 'title', '')), body = coalesce(p ->> 'body', ''),
      title_en = btrim(coalesce(p ->> 'title_en', '')), body_en = coalesce(p ->> 'body_en', ''),
      cta = btrim(coalesce(p ->> 'cta', '')), cta_en = btrim(coalesce(p ->> 'cta_en', '')), url = btrim(coalesce(p ->> 'url', '')),
      audience = coalesce(p -> 'audience', '{}'::jsonb),
      ch_app = coalesce((p ->> 'ch_app')::boolean, true), ch_push = coalesce((p ->> 'ch_push')::boolean, false),
      ch_email = coalesce((p ->> 'ch_email')::boolean, false),
      starts_at = nullif(p ->> 'starts_at', '')::timestamptz, ends_at = nullif(p ->> 'ends_at', '')::timestamptz,
      status = 'draft'
    where id = aid;
  else
    insert into public.announcements (kind, view, title, body, title_en, body_en, cta, cta_en, url, audience, ch_app, ch_push, ch_email, starts_at, ends_at, created_by)
    values (coalesce(p ->> 'kind', 'info'), coalesce(p ->> 'view', 'card'), btrim(coalesce(p ->> 'title', '')), coalesce(p ->> 'body', ''),
            btrim(coalesce(p ->> 'title_en', '')), coalesce(p ->> 'body_en', ''), btrim(coalesce(p ->> 'cta', '')), btrim(coalesce(p ->> 'cta_en', '')),
            btrim(coalesce(p ->> 'url', '')), coalesce(p -> 'audience', '{}'::jsonb),
            coalesce((p ->> 'ch_app')::boolean, true), coalesce((p ->> 'ch_push')::boolean, false), coalesce((p ->> 'ch_email')::boolean, false),
            nullif(p ->> 'starts_at', '')::timestamptz, nullif(p ->> 'ends_at', '')::timestamptz, auth.uid())
    returning id into aid;
  end if;
  return aid;
end $$;

/** Kitle sayısı (gönderilmeden önce formda gösterilir). */
create or replace function public.admin_announcement_count(aud jsonb)
returns int language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return (select count(*) from public.announcement_audience(coalesce(aud, '{}'::jsonb)));
end $$;

/** Seçili kanallardan bir alıcıya: bildirim ve e-postayı kuyruğa ekler (dispatch ve test ortak). */
create or replace function public.announcement_deliver(a public.announcements, r public.announcement_recipients, do_push boolean, do_mail boolean)
returns void language plpgsql security definer set search_path = public as $$
declare pr public.profiles; en boolean; mail text;
begin
  select * into pr from public.profiles where id = r.user_id;
  en := pr.lang = 'en' and a.title_en <> '';
  if do_push and a.ch_push and r.push_at is null and not r.push_skip then
    if coalesce((pr.settings ->> 'push')::boolean, true) or r.test then
      insert into public.notifications (user_id, title, body, url, tag)
      values (r.user_id, case when en then a.title_en else a.title end,
              left(case when en then coalesce(nullif(a.body_en, ''), a.body) else a.body end, 300),
              case when a.url like '/uygulama%' then a.url else '/uygulama' end, 'duyuru-' || a.id)
      on conflict do nothing;
      update public.announcement_recipients set push_at = now() where announcement_id = a.id and user_id = r.user_id;
    else
      update public.announcement_recipients set push_skip = true where announcement_id = a.id and user_id = r.user_id;
    end if;
  end if;
  if do_mail and a.ch_email and r.mail_at is null and not r.mail_skip then
    select email into mail from auth.users where id = r.user_id;
    if coalesce(mail, '') <> '' and (coalesce((pr.settings ->> 'duyuruMail')::boolean, true) or r.test) then
      insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
      values ('duyuru', mail, case when en then 'en' else 'tr' end,
              jsonb_build_object('kind', a.kind, 'name', pr.name,
                'title', case when en then a.title_en else a.title end,
                'body', case when en then coalesce(nullif(a.body_en, ''), a.body) else a.body end,
                'cta', case when en then coalesce(nullif(a.cta_en, ''), a.cta) else a.cta end,
                'url', a.url, 'token', r.token),
              'duyuru-' || a.id || '-' || r.user_id || case when r.test then '-test-' || extract(epoch from now())::bigint else '' end)
      on conflict do nothing;
      update public.announcement_recipients set mail_at = now() where announcement_id = a.id and user_id = r.user_id;
    else
      update public.announcement_recipients set mail_skip = true where announcement_id = a.id and user_id = r.user_id;
    end if;
  end if;
end $$;
revoke execute on function public.announcement_deliver(public.announcements, public.announcement_recipients, boolean, boolean) from public, anon, authenticated;

/** "Bana test gönder": yöneticinin kendisine seçili kanallardan hemen gönderir; uygulama içi kart/şerit de yalnız ona görünür. */
create or replace function public.admin_announcement_test(aid bigint)
returns void language plpgsql security definer set search_path = public as $$
declare a public.announcements; r public.announcement_recipients;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  select * into a from public.announcements where id = aid;
  if a.id is null then raise exception 'Duyuru bulunamadı' using errcode = 'P0002'; end if;
  insert into public.announcement_recipients (announcement_id, user_id, test) values (aid, auth.uid(), true)
  on conflict (announcement_id, user_id) do update set push_at = null, push_skip = false, mail_at = null, mail_skip = false,
    seen_at = null, dismissed_at = null, clicked_at = null
  returning * into r;
  -- Aynı gün ikinci test bildirimi tekil dizinde düşmesin diye öncekini sil.
  delete from public.notifications where user_id = auth.uid() and tag = 'duyuru-' || aid;
  perform public.announcement_deliver(a, r, true, true);
end $$;

/** Kitleyi doldurur ve gönderimi başlatır (dispatch dakikada bir gruplar halinde ilerletir). */
create or replace function public.announcement_start(aid bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into public.announcement_recipients (announcement_id, user_id)
  select aid, u from public.announcement_audience((select audience from public.announcements where id = aid)) u
  on conflict (announcement_id, user_id) do update set test = false;
  update public.announcements set status = 'sending', sent_at = now(),
    recipients = (select count(*) from public.announcement_recipients where announcement_id = aid)
  where id = aid;
end $$;
revoke execute on function public.announcement_start(bigint) from public, anon, authenticated;

/** Gönder: başlangıç ileri tarihse zamanlar, değilse hemen başlatır. Telefon bildirimi 21:00–09:00 arasına düşüyorsa
    force olmadan {quiet:true} döner (yönetici uyarıyı onaylarsa force ile yeniden çağırır). */
create or replace function public.admin_announcement_send(aid bigint, force boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.announcements; at timestamptz;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  select * into a from public.announcements where id = aid for update;
  if a.id is null then raise exception 'Duyuru bulunamadı' using errcode = 'P0002'; end if;
  if a.status not in ('draft', 'scheduled') then raise exception 'Bu duyuru zaten gönderildi' using errcode = '22023'; end if;
  at := greatest(coalesce(a.starts_at, now()), now());
  if a.ends_at is not null and a.ends_at <= at then raise exception 'Bitiş tarihi geçmiş' using errcode = '22023'; end if;
  if a.ch_push and not force and public.announcement_quiet(at) then
    return jsonb_build_object('quiet', true);
  end if;
  if a.starts_at is not null and a.starts_at > now() + interval '1 minute' then
    update public.announcements set status = 'scheduled' where id = aid;
    perform public.audit('announce.schedule', aid::text, jsonb_build_object('at', a.starts_at));
    return jsonb_build_object('scheduled', true);
  end if;
  perform public.announcement_start(aid);
  perform public.announcement_dispatch(aid);
  perform public.audit('announce.send', aid::text, jsonb_build_object('recipients', (select recipients from public.announcements where id = aid)));
  return jsonb_build_object('sent', true, 'recipients', (select recipients from public.announcements where id = aid));
end $$;

/** Durdur: zamanlanmış ya da süren gönderim durur; uygulama içinde de artık görünmez. */
create or replace function public.admin_announcement_cancel(aid bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  update public.announcements set status = 'cancelled' where id = aid and status in ('draft', 'scheduled', 'sending', 'sent');
  perform public.audit('announce.cancel', aid::text, '{}'::jsonb);
end $$;

/** Gönderilenler ve taslaklar: kitle, ulaşan (bildirim ya da e-posta kuyruğa alınan), gören, tıklayan. */
create or replace function public.admin_announcements()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(to_jsonb(a) || jsonb_build_object(
      'reached', (select count(*) from public.announcement_recipients r where r.announcement_id = a.id and not r.test and (r.push_at is not null or r.mail_at is not null)),
      'pushed', (select count(*) from public.announcement_recipients r where r.announcement_id = a.id and not r.test and r.push_at is not null),
      'mailed', (select count(*) from public.announcement_recipients r where r.announcement_id = a.id and not r.test and r.mail_at is not null),
      'seen', (select count(*) from public.announcement_recipients r where r.announcement_id = a.id and not r.test and r.seen_at is not null),
      'clicked', (select count(*) from public.announcement_recipients r where r.announcement_id = a.id and not r.test and r.clicked_at is not null))
    order by a.created_at desc)
    from (select * from public.announcements order by created_at desc limit 100) a), '[]'::jsonb);
end $$;

-- ---- Gönderim (zamanlanmış iş) --------------------------------------------------------------------------------------
/** Zamanı gelen duyuruyu başlatır; süren gönderimlerde dakikada en çok 100 bildirim ve 20 e-posta kuyruğa ekler. */
create or replace function public.announcement_dispatch(only_id bigint default null)
returns int language plpgsql security definer set search_path = public as $$
declare a public.announcements; r public.announcement_recipients; n int := 0;
begin
  for a in select * from public.announcements where status = 'scheduled' and starts_at <= now() and (only_id is null or id = only_id) loop
    perform public.announcement_start(a.id);
  end loop;
  for a in select * from public.announcements where status = 'sending' and (only_id is null or id = only_id) loop
    if a.ends_at is not null and a.ends_at <= now() then
      update public.announcements set status = 'sent' where id = a.id; continue;
    end if;
    for r in select * from public.announcement_recipients where announcement_id = a.id and a.ch_push and push_at is null and not push_skip limit 100 loop
      perform public.announcement_deliver(a, r, true, false); n := n + 1;
    end loop;
    for r in select * from public.announcement_recipients where announcement_id = a.id and a.ch_email and mail_at is null and not mail_skip limit 20 loop
      perform public.announcement_deliver(a, r, false, true); n := n + 1;
    end loop;
    if not exists (select 1 from public.announcement_recipients where announcement_id = a.id
                    and ((a.ch_push and push_at is null and not push_skip) or (a.ch_email and mail_at is null and not mail_skip))) then
      update public.announcements set status = 'sent' where id = a.id;
    end if;
  end loop;
  return n;
end $$;
revoke execute on function public.announcement_dispatch(bigint) from public, anon, authenticated;

-- ---- Kullanıcı işlevleri --------------------------------------------------------------------------------------------
/** Bana gösterilecek uygulama içi duyurular: yayında (ya da bana test), süresi dolmamış, kapatmadığım. */
create or replace function public.my_announcements()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'kind', a.kind, 'view', a.view, 'title', a.title, 'body', a.body,
           'title_en', a.title_en, 'body_en', a.body_en, 'cta', a.cta, 'cta_en', a.cta_en, 'url', a.url, 'seen', r.seen_at is not null)
         order by a.sent_at desc nulls first, a.id desc), '[]'::jsonb)
  from public.announcement_recipients r join public.announcements a on a.id = r.announcement_id
  where r.user_id = auth.uid() and a.ch_app and r.dismissed_at is null
    and (a.status in ('sending', 'sent') or (r.test and a.status in ('draft', 'scheduled')))
    and (a.ends_at is null or a.ends_at > now())
$$;
revoke execute on function public.my_announcements() from public, anon;
grant execute on function public.my_announcements() to authenticated;

/** Gördü / kapattı / tıkladı. */
create or replace function public.announcement_mark(aid bigint, what text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if what not in ('seen', 'dismiss', 'click') then raise exception 'Geçersiz işlem' using errcode = '22023'; end if;
  update public.announcement_recipients set
    seen_at = coalesce(seen_at, now()),
    dismissed_at = case when what = 'dismiss' then coalesce(dismissed_at, now()) else dismissed_at end,
    clicked_at = case when what = 'click' then coalesce(clicked_at, now()) else clicked_at end
  where announcement_id = aid and user_id = auth.uid();
end $$;
revoke execute on function public.announcement_mark(bigint, text) from public, anon;
grant execute on function public.announcement_mark(bigint, text) to authenticated;

/** E-postadaki "Duyuru e-postalarını alma" bağlantısı (girişsiz): jetonun sahibinin duyuru e-postalarını kapatır. */
create or replace function public.announcement_unsubscribe(t uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare uid uuid;
begin
  select user_id into uid from public.announcement_recipients where token = t;
  if uid is null then return false; end if;
  update public.profiles set settings = coalesce(settings, '{}'::jsonb) || '{"duyuruMail": false}'::jsonb where id = uid;
  return true;
end $$;
revoke execute on function public.announcement_unsubscribe(uuid) from public;
grant execute on function public.announcement_unsubscribe(uuid) to anon, authenticated;

do $$ begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    revoke execute on function public.announcement_audience(jsonb) from service_role;
  end if;
end $$;

revoke execute on function public.admin_announcement_save(jsonb) from public, anon;
revoke execute on function public.admin_announcement_count(jsonb) from public, anon;
revoke execute on function public.admin_announcement_test(bigint) from public, anon;
revoke execute on function public.admin_announcement_send(bigint, boolean) from public, anon;
revoke execute on function public.admin_announcement_cancel(bigint) from public, anon;
revoke execute on function public.admin_announcements() from public, anon;
grant execute on function public.admin_announcement_save(jsonb) to authenticated;
grant execute on function public.admin_announcement_count(jsonb) to authenticated;
grant execute on function public.admin_announcement_test(bigint) to authenticated;
grant execute on function public.admin_announcement_send(bigint, boolean) to authenticated;
grant execute on function public.admin_announcement_cancel(bigint) to authenticated;
grant execute on function public.admin_announcements() to authenticated;
revoke execute on function public.announcement_quiet(timestamptz) from public, anon;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-duyuru';
    perform cron.schedule('anahtar-duyuru', '* * * * *', 'select public.announcement_dispatch()');
  end if;
end $$;

-- ===== migration: 20261129011507_kurumsal_odeme_kurum.sql =====
-- kurumsal ödeme kurum
-- Kurumsal ödeme isteği kuruma bağlanır ve müşteri tarafı eklenir:
--   * corp_payments.org_id / period / due_on / receipt / auto: istek kuruma ve döneme (ayın ilk günü) bağlı; aynı kurum ve dönem için
--     iptal edilmemiş ikinci istek açılamaz (benzersiz dizin).
--   * organizations.pay_code: kurumun kalıcı açıklama kodu (site sakinlerindeki gen_pay_code mantığı); her ay aynı kod kullanılır.
--     organizations.auto_pay: her ayın 1'inde otomatik istek (varsayılan kapalı; yönetici kurum kartından açar).
--   * admin_org_pay_request: yönetici, Kurumlar → "Ödeme iste". İstek master yöneticiye gider (Havale/EFT e-postası + bildirim).
--   * pay_confirm: kurum isteği ödenince paket master'a tanımlanır (grant_plan) ve sözleşme bitişi ödenen dönemin sonuna uzar.
--   * my_corp_payments: müşteri yalnız kendine açılmış, kuruma bağlı bekleyen istekleri görür (bireysel hesaplara hiç dönmez).
--   * corp_pay_receipt: müşteri dekont yükler ("odeme-<kişi>/" klasörü); yöneticiye bildirim.
--   * org_pay_daily (cron): ayın 1'inde otomatik istekler; son ödemeden 3 gün önce ve gecikince müşteriye birer kez hatırlatma.
-- Yalnız ekleme: eski istemciyle uyumlu, yeniden çalıştırılabilir.

alter table public.corp_payments add column if not exists org_id uuid references public.organizations(id) on delete set null;
alter table public.corp_payments add column if not exists period date;
alter table public.corp_payments add column if not exists due_on date;
alter table public.corp_payments add column if not exists receipt jsonb;
alter table public.corp_payments add column if not exists auto boolean not null default false;
create index if not exists corp_payments_org on public.corp_payments (org_id);
create unique index if not exists corp_payments_org_period on public.corp_payments (org_id, period)
  where org_id is not null and period is not null and status <> 'cancelled';

alter table public.organizations add column if not exists pay_code text default public.gen_pay_code();
alter table public.organizations add column if not exists auto_pay boolean not null default false;
-- Eski kurumlara kod: boş olanlara yaz, olası çakışmayı (çok düşük olasılık) yeni kodla çöz.
do $$
begin
  update public.organizations set pay_code = public.gen_pay_code() where pay_code is null;
  loop
    update public.organizations o set pay_code = public.gen_pay_code()
     where o.id in (select id from (select id, row_number() over (partition by pay_code order by created_at) rn from public.organizations) x where rn > 1);
    exit when not found;
  end loop;
end $$;
create unique index if not exists organizations_pay_code_key on public.organizations (pay_code);

/** İç işlev: kurum için ödeme isteği açar (yönetici formu ve aylık otomatik iş kullanır).
    İstek master yöneticiye bağlanır; Havale/EFT'de banka bilgisi saklanır, e-posta kuyruğa girer (açıklama kodu: kurumun kodu);
    master'a bildirim gider (dokununca ödeme kartı açılır). Master ya da banka hesabı yoksa hata. */
create or replace function public.org_pay_make(oid uuid, m text, amt numeric, per date, due date, n int, sec text, acc_id uuid, why text, is_auto boolean)
returns public.corp_payments language plpgsql security definer set search_path = public as $$
declare
  o public.organizations; mu uuid; acc public.pay_accounts; r public.corp_payments; mail text; nm text;
  pe date; til timestamptz;
begin
  select * into o from public.organizations where id = oid;
  if o.id is null then raise exception 'Kurum bulunamadı' using errcode = 'P0002'; end if;
  select user_id into mu from public.org_members where org_id = oid and is_master;
  if mu is null then raise exception 'Kurumun master yöneticisi yok' using errcode = '22023'; end if;
  if m is null or m not in ('havale','pos') then raise exception 'Ödeme yöntemi seç' using errcode = '22023'; end if;
  if amt is null or amt <= 0 then raise exception 'Tutarı yaz' using errcode = '22023'; end if;
  if per is null then raise exception 'Dönemi seç' using errcode = '22023'; end if;
  per := date_trunc('month', per)::date;
  pe := (per + interval '1 month' - interval '1 day')::date;
  til := ((pe + 1)::timestamp at time zone 'Europe/Istanbul');
  n := coalesce(n, o.units, (select count(*)::int from public.properties p where p.org_id = oid), 1);
  if n < 1 then n := 1; end if;
  sec := coalesce(nullif(sec, ''), o.sector);
  if sec not in ('site','avm','gyo','depo','emlak','family','diger') then raise exception 'Sektör gerekli' using errcode = '22023'; end if;
  if exists (select 1 from public.corp_payments c where c.org_id = oid and c.period = per and c.status <> 'cancelled') then
    raise exception 'Bu dönem için zaten ödeme isteği var' using errcode = '23505';
  end if;
  if m = 'havale' then
    select * into acc from public.pay_accounts where id = acc_id;
    if acc.id is null then select * into acc from public.pay_accounts where is_default; end if;
    if acc.id is null then select * into acc from public.pay_accounts order by created_at limit 1; end if;
    if acc.id is null then raise exception 'Önce Ödeme ayarlarından banka hesabı ekle' using errcode = '22023'; end if;
  end if;
  insert into public.corp_payments (user_id, org_id, method, plan, units, sector, until, amount, account, why, created_by, period, due_on, auto)
  values (mu, oid, m, 'kurumsal', n, sec, til, round(amt, 2),
          case when m = 'havale' then jsonb_build_object('bank', acc.bank, 'holder', acc.holder, 'iban', acc.iban, 'note', acc.note) end,
          coalesce(nullif(btrim(why), ''), o.name || ' · ' || to_char(per, 'YYYY-MM')), auth.uid(), per, due, coalesce(is_auto, false))
  returning * into r;
  select lower(email) into mail from auth.users where id = mu;
  select name into nm from public.profiles where id = mu;
  if m = 'havale' and mail is not null then
    insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
    values ('havale_bilgi', mail, 'tr', jsonb_build_object('name', nm, 'plan', 'kurumsal', 'units', n, 'amount', r.amount, 'ref', o.pay_code,
            'until', til, 'bank', acc.bank, 'holder', acc.holder, 'iban', acc.iban, 'note', acc.note), 'havale-' || r.ref)
    on conflict do nothing;
  end if;
  -- Bildirim (corp-req-…): Havale/EFT e-postası ayrıca gittiği için push fonksiyonu bunun için bildirim e-postası üretmez.
  insert into public.notifications (user_id, title, body, url, tag)
  values (mu, 'Ödeme isteğiniz var: ' || public.fmt_tl(r.amount),
          case when m = 'havale' then 'Havale bilgileri için dokunun.' else 'Kartla ödemek için dokunun.' end,
          '/uygulama?odeme=' || r.id, 'corp-req-' || r.id)
  on conflict do nothing;
  perform public.audit('pay.request', mu::text, jsonb_build_object('ref', r.ref, 'org', oid, 'method', m, 'period', per, 'amount', r.amount, 'auto', coalesce(is_auto, false)));
  return r;
end $$;
revoke execute on function public.org_pay_make(uuid, text, numeric, date, date, int, text, uuid, text, boolean) from public, anon, authenticated;

/** Yönetici: Kurumlar → "Ödeme iste". p: {method, amount, period: 'YYYY-MM', due_on?: 'YYYY-MM-DD', units?, sector?, account_id?, why?}.
    Döner: {id, ref, code, email, phone, name, account}. */
create or replace function public.admin_org_pay_request(oid uuid, p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.corp_payments; per date; due date; mail text; ph text; nm text; code text;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if coalesce(p ->> 'period', '') !~ '^\d{4}-\d{2}$' then raise exception 'Dönemi YYYY-AA biçiminde yaz' using errcode = '22023'; end if;
  per := (p ->> 'period' || '-01')::date;
  if coalesce(p ->> 'due_on', '') <> '' then
    if p ->> 'due_on' !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Son ödeme tarihini YYYY-AA-GG biçiminde yaz' using errcode = '22023'; end if;
    due := (p ->> 'due_on')::date;
  end if;
  r := public.org_pay_make(oid, p ->> 'method', nullif(p ->> 'amount', '')::numeric, per, due, nullif(p ->> 'units', '')::int,
                           p ->> 'sector', nullif(p ->> 'account_id', '')::uuid, p ->> 'why', false);
  select lower(email) into mail from auth.users where id = r.user_id;
  select phone, name into ph, nm from public.profiles where id = r.user_id;
  select pay_code into code from public.organizations where id = oid;
  return jsonb_build_object('id', r.id, 'ref', r.ref, 'code', code, 'email', mail, 'phone', coalesce(ph, ''), 'name', coalesce(nm, ''), 'account', r.account);
end $$;
revoke execute on function public.admin_org_pay_request(uuid, jsonb) from public, anon;
grant execute on function public.admin_org_pay_request(uuid, jsonb) to authenticated;

/** Yönetici: kurumun aylık otomatik ödeme isteğini açar/kapatır. */
create or replace function public.admin_org_auto_pay(oid uuid, on_ boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  update public.organizations set auto_pay = coalesce(on_, false), updated_at = now() where id = oid;
  if not found then raise exception 'Kurum bulunamadı' using errcode = 'P0002'; end if;
  perform public.audit('org.auto_pay', oid::text, jsonb_build_object('on', coalesce(on_, false)));
end $$;
revoke execute on function public.admin_org_auto_pay(uuid, boolean) from public, anon;
grant execute on function public.admin_org_auto_pay(uuid, boolean) to authenticated;

/** İç işlev: ödeme alındı. Bekleyen isteği ödendi yapar ve paketi tanımlar (aynı istek ikinci kez işlenmez).
    Kurum isteğinde sözleşme bitişi ödenen dönemin sonuna uzar (daha ileriyse değişmez). */
create or replace function public.pay_confirm(pref text, provider_ref text default null)
returns boolean language plpgsql security definer set search_path = public as $$
declare r public.corp_payments; pe date;
begin
  select * into r from public.corp_payments where ref = pref for update;
  if r.id is null or r.status <> 'pending' then return false; end if;
  update public.corp_payments set status = 'paid', paid_at = now(), provider_ref = coalesce(pay_confirm.provider_ref, corp_payments.provider_ref) where id = r.id;
  perform public.grant_plan(r.user_id, r.plan, r.until, 'Ödeme ' || r.ref || ' (' || r.method || ')', r.units, r.sector);
  if r.org_id is not null then
    pe := case when r.period is not null then (r.period + interval '1 month' - interval '1 day')::date
               else (r.until at time zone 'Europe/Istanbul')::date end;
    if pe is not null then
      update public.organizations set contract_until = greatest(coalesce(contract_until, pe), pe), updated_at = now() where id = r.org_id;
    end if;
  end if;
  return true;
end $$;
revoke execute on function public.pay_confirm(text, text) from public, anon, authenticated;

/** Müşteri: kendisine açılmış, kuruma bağlı bekleyen ödeme istekleri (ana ekrandaki "Ödeme bekliyor" kartı).
    Bireysel paket istekleri (org_id boş) hiç dönmez: kart yalnız kurum yöneticisine görünür. */
create or replace function public.my_corp_payments()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', c.id, 'org', o.name, 'amount', c.amount, 'method', c.method, 'period', c.period, 'due_on', c.due_on,
      'code', o.pay_code, 'bank', c.account ->> 'bank', 'holder', c.account ->> 'holder', 'iban', c.account ->> 'iban',
      'pay_url', c.pay_url, 'receipt', c.receipt is not null, 'receipt_name', c.receipt ->> 'name', 'created_at', c.created_at)
    order by c.created_at), '[]'::jsonb)
  from public.corp_payments c join public.organizations o on o.id = c.org_id
  where c.user_id = auth.uid() and c.status = 'pending' and c.org_id is not null
$$;
revoke execute on function public.my_corp_payments() from public, anon;
grant execute on function public.my_corp_payments() to authenticated;

/** Müşteri: bekleyen isteğe dekont ekler. Dosya önce "odeme-<kişi>/" klasörüne yüklenir; yöneticilere bildirim gider. */
create or replace function public.corp_pay_receipt(pid uuid, path text, name text)
returns void language plpgsql security definer set search_path = public as $$
declare r public.corp_payments;
begin
  select * into r from public.corp_payments where id = pid and user_id = auth.uid() and org_id is not null;
  if r.id is null then raise exception 'Ödeme bulunamadı' using errcode = 'P0002'; end if;
  if r.status <> 'pending' then raise exception 'Bu ödeme zaten sonuçlandı' using errcode = '22023'; end if;
  if coalesce(path, '') not like 'odeme-' || auth.uid()::text || '/%' then raise exception 'Geçersiz dosya' using errcode = '22023'; end if;
  update public.corp_payments set receipt = jsonb_build_object('path', path, 'name', left(coalesce(nullif(btrim(name), ''), 'Dekont'), 120), 'at', now())
   where id = pid;
  insert into public.notifications (user_id, title, body, url, tag)
  select a.user_id, 'Dekont yüklendi: ' || r.ref, public.fmt_tl(r.amount) || ' · Kurumsal ödeme → Ödeme istekleri', '/admin', 'corp-rcpt-' || r.id || '-' || a.user_id
  from public.admins a
  on conflict do nothing;
end $$;
revoke execute on function public.corp_pay_receipt(uuid, text, text) from public, anon;
grant execute on function public.corp_pay_receipt(uuid, text, text) to authenticated;

-- Dekont dosyası: "odeme-<kişi>/<dosya>" klasörüne yalnız kişinin kendisi yükler; okuma evim_read kuralıyla (yükleyen ve yönetici).
drop policy if exists corp_receipt_write on storage.objects;
create policy corp_receipt_write on storage.objects for insert to authenticated
  with check (bucket_id = 'evim' and (storage.foldername(name))[1] = 'odeme-' || (select auth.uid())::text);

/** Günlük iş (cron): ayın 1'inde aylık otomatik istekler; ardından müşteriye hatırlatmalar.
    Otomatik istek: auto_pay açık, etkin, sözleşmesi bitmemiş, sözleşme bedeli girilmiş ve master yöneticisi olan kurum;
    tutar sözleşme bedeli, yöntem Havale/EFT, son ödeme ayın 10'u. Aynı kurum ve dönem için ikinci istek açılmaz.
    Hatırlatma: son ödemeden 3 gün önce ve son ödeme günü geçince birer kez (bildirim; push fonksiyonu bildirim e-postasını da gönderir).
    Döner: {created, reminded}. */
create or replace function public.org_pay_daily(d date default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  today date := coalesce(d, (now() at time zone 'Europe/Istanbul')::date);
  per date := date_trunc('month', today)::date;
  k record; made int := 0; before int; rem int;
begin
  if extract(day from today) = 1 then
    for k in
      select x.id, (x.billing ->> 'monthly_fee')::numeric as fee from public.organizations x
       where x.auto_pay and x.status = 'active' and (x.contract_until is null or x.contract_until >= today)
         and coalesce(x.billing ->> 'monthly_fee', '') ~ '^[0-9]+(\.[0-9]+)?$' and (x.billing ->> 'monthly_fee')::numeric > 0
         and exists (select 1 from public.org_members m where m.org_id = x.id and m.is_master)
         and not exists (select 1 from public.corp_payments c where c.org_id = x.id and c.period = per and c.status <> 'cancelled')
    loop
      begin
        perform public.org_pay_make(k.id, 'havale', k.fee, per, per + 9, null, null, null, null, true);
        made := made + 1;
      exception when others then
        -- Bir kurumun hatası (ör. banka hesabı yok) diğerlerini durdurmaz.
        raise warning 'org_pay_daily %: %', k.id, sqlerrm;
      end;
    end loop;
  end if;
  select count(*) into before from public.notifications;
  insert into public.notifications (user_id, title, body, url, tag)
  select c.user_id, 'Ödeme hatırlatması: ' || public.fmt_tl(c.amount),
         o.name || ' · son ödeme ' || to_char(c.due_on, 'DD.MM.YYYY') || '. Havale bilgileri için dokunun.',
         '/uygulama?odeme=' || c.id, 'corp-rem3-' || c.id
  from public.corp_payments c join public.organizations o on o.id = c.org_id
  where c.status = 'pending' and c.due_on is not null and today >= c.due_on - 3 and today <= c.due_on
  on conflict do nothing;
  insert into public.notifications (user_id, title, body, url, tag)
  select c.user_id, 'Ödemeniz gecikti: ' || public.fmt_tl(c.amount),
         o.name || ' · son ödeme ' || to_char(c.due_on, 'DD.MM.YYYY') || ' idi. Havale bilgileri için dokunun.',
         '/uygulama?odeme=' || c.id, 'corp-late-' || c.id
  from public.corp_payments c join public.organizations o on o.id = c.org_id
  where c.status = 'pending' and c.due_on is not null and today > c.due_on
  on conflict do nothing;
  rem := (select count(*) from public.notifications) - before;
  return jsonb_build_object('created', made, 'reminded', rem);
end $$;
revoke execute on function public.org_pay_daily(date) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'anahtar-org-pay';
    perform cron.schedule('anahtar-org-pay', '0 6 * * *', 'select public.org_pay_daily()');
  end if;
end $$;

/** Kurumlar listesi: son ödeme isteği de döner (Hesaplar → Kurum kutusu ve kurum kartı). */
create or replace function public.admin_orgs()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(to_jsonb(o) || jsonb_build_object(
      'members', (select count(*) from public.org_members m where m.org_id = o.id),
      'unit_count', (select count(*) from public.properties p where p.org_id = o.id),
      'master', (select jsonb_build_object('id', m.user_id, 'name', p.name, 'email', u.email)
                 from public.org_members m join public.profiles p on p.id = m.user_id left join auth.users u on u.id = m.user_id
                 where m.org_id = o.id and m.is_master),
      'master_invite', (select i.code from public.org_invites i where i.org_id = o.id and i.master and i.accepted_by is null
                        and i.expires_at > now() order by i.created_at desc limit 1),
      'last_pay', (select jsonb_build_object('id', c.id, 'ref', c.ref, 'status', c.status, 'amount', c.amount, 'period', c.period,
                          'due_on', c.due_on, 'created_at', c.created_at, 'paid_at', c.paid_at, 'receipt', c.receipt is not null)
                   from public.corp_payments c where c.org_id = o.id and c.status <> 'cancelled' order by c.created_at desc limit 1))
    order by o.created_at desc) from public.organizations o), '[]'::jsonb);
end $$;
grant execute on function public.admin_orgs() to authenticated;

/** Hesapların rolleri: kurum rolünde kurum kimliği, master bilgisi ve rol adı da döner (Hesaplar'daki etiketler). */
create or replace function public.admin_user_roles()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  return coalesce((
    with r as (
      select a.user_id as uid, 'admin' as k, null::text as org, null::text as sector, null::uuid as org_id, false as master, null::text as role from public.admins a
      union select p.id, 'landlord', null, null, null, false, null from public.profiles p
        where p.role = 'landlord' or exists (select 1 from public.properties x where x.owner_id = p.id)
      union select m.user_id, 'tenant', null, null, null, false, null from public.memberships m where m.role = 'tenant'
      union select s.user_id, case when s.role = 'malik' then 'site_malik' else 'site_kiraci' end, o.name, o.sector, null, false, null
        from public.site_residents s join public.organizations o on o.id = s.org_id where s.user_id is not null
      union select om.user_id, 'org', o.name, o.sector, o.id, om.is_master, rl.name
        from public.org_members om join public.organizations o on o.id = om.org_id left join public.org_roles rl on rl.id = om.role_id
      union select t.member_id, 'team', null, null, null, false, null from public.team_members t
      union select p.id, 'team', null, null, null, false, null from public.profiles p where p.role = 'team'
    )
    select jsonb_object_agg(uid, roles) from (
      select uid, jsonb_agg(jsonb_build_object('k', k, 'org', org, 'sector', sector, 'org_id', org_id, 'master', master, 'role', role) order by k, org) as roles
      from r group by uid
    ) g), '{}'::jsonb);
end $$;
revoke execute on function public.admin_user_roles() from public, anon;
grant execute on function public.admin_user_roles() to authenticated;

-- ===== migration: 20261129103851_kurumsal_ekstre_paket.sql =====
-- kurumsal ekstre paket
-- 1) Yönetici paneli → Kurumsal ödeme: anahtar'ın banka ekstresinden ödeme onayı. Ekstre yönetici cihazında okunur, gelen havaleler kurumun
--    açıklama koduyla (organizations.pay_code) bekleyen isteklere eşleşir; onaylanan hareketin yalnız parmak izi saklanır (corp_bank_txns),
--    aynı hareket ikinci kez işlenemez. Onay "Ödeme alındı" ile aynıdır (pay_confirm: paket, sözleşme uzaması, bildirim).
-- 2) Bireysel mülk sahibinde ekstreden kira tahsilatı Başlangıç paketinde kapalı: Profesyonel, Kurumsal, kurum üyeleri ve denemede olanlar
--    (satın alma sayfasında Başlangıç'ı seçmediyse) kullanır. ekstre_ok sunucuda denetler; rent_bank_apply mülk sahibinin paketine bakar.
-- Yalnız ekleme ve işlev güncellemesi: eski istemciyle uyumlu, yeniden çalıştırılabilir.

create table if not exists public.corp_bank_txns (
  id         uuid primary key default gen_random_uuid(),
  fp         text not null unique check (fp ~ '^[0-9a-f]{16}$'),
  txn_date   date not null,
  amount     numeric not null check (amount > 0),
  bank       text not null default '' check (length(bank) <= 40),
  payment_id uuid references public.corp_payments(id) on delete set null,
  created_by uuid references public.profiles(id) on delete set null default auth.uid(),
  created_at timestamptz not null default now()
);
alter table public.corp_bank_txns enable row level security;
drop policy if exists corp_bank_txns_admin_read on public.corp_bank_txns;
create policy corp_bank_txns_admin_read on public.corp_bank_txns for select to authenticated using ((select public.is_admin()));
grant select on public.corp_bank_txns to authenticated;

/** Yönetici: ekstredeki gelen havaleyle bekleyen kurum isteğini ödendi yapar. Aynı hareket daha önce işlendiyse false. */
create or replace function public.admin_corp_bank_apply(pid uuid, fp text, txn_date date, amount numeric, bank text)
returns boolean language plpgsql security definer set search_path = public as $$
declare r public.corp_payments;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  if amount is null or amount <= 0 then raise exception 'Tutar geçersiz' using errcode = '22023'; end if;
  select * into r from public.corp_payments where id = pid for update;
  if r.id is null then raise exception 'Ödeme bulunamadı' using errcode = 'P0002'; end if;
  if r.status <> 'pending' then raise exception 'Bu ödeme zaten sonuçlandı' using errcode = '22023'; end if;
  insert into public.corp_bank_txns (fp, txn_date, amount, bank, payment_id)
  values (admin_corp_bank_apply.fp, admin_corp_bank_apply.txn_date, admin_corp_bank_apply.amount, left(coalesce(bank, ''), 40), pid)
  on conflict on constraint corp_bank_txns_fp_key do nothing;
  if not found then return false; end if;
  perform public.pay_confirm(r.ref, 'ekstre:' || admin_corp_bank_apply.fp);
  perform public.audit('pay.paid', r.user_id::text, jsonb_build_object('ref', r.ref, 'via', 'ekstre', 'amount', amount));
  return true;
end $$;
revoke execute on function public.admin_corp_bank_apply(uuid, text, date, numeric, text) from public, anon;
grant execute on function public.admin_corp_bank_apply(uuid, text, date, numeric, text) to authenticated;

/** Ekstreden tahsilat bu hesabın paketinde var mı: Profesyonel, Kurumsal (ve eski "pro"), kurum üyesi; denemede Başlangıç seçilmediyse. */
create or replace function public.ekstre_ok(uid uuid)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare st jsonb := public.access_state(uid); pl text := st ->> 'plan';
begin
  if coalesce((st ->> 'access')::boolean, false) is false then return false; end if;
  if pl in ('bes', 'kurumsal', 'pro') then return true; end if;
  if exists (select 1 from public.org_members m join public.organizations o on o.id = m.org_id
             where m.user_id = uid and o.status = 'active' and (o.contract_until is null or o.contract_until >= current_date)) then return true; end if;
  if pl = 'trial' then
    return coalesce((select settings -> 'planChoice' ->> 'plan' from public.profiles where id = uid), '') <> 'tek';
  end if;
  return false;
end $$;
revoke execute on function public.ekstre_ok(uuid) from public, anon, authenticated;

create or replace function public.rent_bank_apply(pid text, fp text, txn_date date, amount numeric, bank text,
                                                  kinds text[], months text[], amounts numeric[], complete boolean[])
returns boolean language plpgsql security definer set search_path = public as $$
declare i int; n int := coalesce(array_length(months, 1), 0); owner uuid; total numeric := 0; cur public.payments; base numeric; rlist text[] := '{}';
begin
  if not public.member_can(pid, 'decide') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  select owner_id into owner from public.properties where id = pid;
  -- Paket: ekstreden tahsilat Başlangıç paketinde yok (mülk sahibinin paketine bakılır; emlakçı da aynı sınıra tabidir).
  if not public.ekstre_ok(owner) then
    raise exception 'Banka ekstresinden tahsilat Profesyonel ve Kurumsal paketlerde var' using errcode = '42501';
  end if;
  if n = 0 or coalesce(array_length(kinds, 1), 0) <> n or coalesce(array_length(amounts, 1), 0) <> n or coalesce(array_length(complete, 1), 0) <> n then
    raise exception 'Eşleşen ay yok' using errcode = '22023'; end if;
  if amount is null or amount <= 0 then raise exception 'Tutar geçersiz' using errcode = '22023'; end if;
  for i in 1 .. n loop
    if kinds[i] not in ('kira','aidat') or months[i] !~ '^\d{4}-(0[1-9]|1[0-2])$' or amounts[i] is null or amounts[i] <= 0 then
      raise exception 'Ay ya da tutar geçersiz' using errcode = '22023'; end if;
    total := total + amounts[i];
    rlist := rlist || (kinds[i] || ':' || months[i]);
  end loop;
  if total > amount + 0.005 then raise exception 'Dağıtılan tutar ödemeyi aşıyor' using errcode = '22023'; end if;
  insert into public.rent_bank_txns (owner_id, property_id, fp, txn_date, amount, bank, refs)
  values (owner, pid, rent_bank_apply.fp, rent_bank_apply.txn_date, rent_bank_apply.amount, left(coalesce(bank, ''), 40), rlist)
  on conflict on constraint rent_bank_txns_owner_id_fp_key do nothing;
  if not found then return false; end if;
  for i in 1 .. n loop
    select * into cur from public.payments p where p.property_id = pid and p.month = months[i] and p.kind = kinds[i] for update;
    if found and cur.status = 'approved' then raise exception 'Bu ay zaten onaylanmış' using errcode = '22023'; end if;
    base := case when found and cur.status = 'partial' then coalesce(cur.amount, 0) else 0 end;
    insert into public.payments (property_id, month, kind, status, amount, paid_on, method, approved_at, reject_reason, updated_at)
    values (pid, months[i], kinds[i], case when complete[i] then 'approved' else 'partial' end, base + amounts[i], rent_bank_apply.txn_date, 'havale',
            case when complete[i] then now() end, null, now())
    on conflict (property_id, month, kind) do update set status = excluded.status, amount = excluded.amount, paid_on = excluded.paid_on,
      method = 'havale', approved_at = excluded.approved_at, reject_reason = null, updated_at = now();
  end loop;
  return true;
end $$;
revoke execute on function public.rent_bank_apply(text, text, date, numeric, text, text[], text[], numeric[], boolean[]) from public, anon;
grant execute on function public.rent_bank_apply(text, text, date, numeric, text, text[], text[], numeric[], boolean[]) to authenticated;

-- ===== migration: 20261129142820_kiracilik_donemi.sql =====
-- kiracılık dönemi (Aşama 1a: bireysel mülk, emlak ofisi, aile ofisi)
-- Sorun: ödeme, mesaj, talep, belge ve dosya okuma izni yalnız "mülkün üyesi mi" diye bakıyordu; yeni kiracı önceki kiracının
-- kayıtlarını görüyordu (KVKK riski). Artık her mülkte kiracılık dönemi tutulur:
--   * tenancies: mülkün dönemi (başlangıç, bitiş, açık/kapalı, girişteki kira ve depozito); mülkte aynı anda tek açık dönem.
--   * tenancy_members: dönemin kiracıları (birden çok kiracı aynı dönemi paylaşır).
--   * Kiracı memberships'e eklenince dönem açılır ya da açık döneme katılır; çıkarılınca ayrılır, son kiracı çıkınca dönem kapanır.
--   * Kiracı yalnız kendi açık döneminin kayıtlarını görür: ödemeler (dönemin ayları), mesajlar ve talepler (dönem içinde),
--     belgeler (döneme ait ya da "mülke ait"), depodaki dosyalar (dönem içinde yüklenen ya da genel belgenin dosyası).
--     Mülk sahibi ve ekibi bütün dönemleri görür. Kira geçmişi belgesi yalnız kiracının dönemini içerir.
--   * documents.tenancy_id: belge yüklenirken açık döneme bağlanır; mülk boşken yüklenen belge "mülke ait" (boş) kalır.
--     Mülk sahibi document_set_general ile belgeyi mülke ait yapabilir ya da döneme geri bağlayabilir.
-- Mevcut veri: bugünkü kiracılar ilk dönem olarak taşınır (başlangıç: sözleşme başlangıcı, yoksa mülke bağlandığı gün);
-- dönem başlangıcından önce yüklenmiş belgeler "mülke ait" sayılır (bugünkü görünürlük korunur).
-- Yeni tablolar ve işlevler, politika güncellemesi; eski istemciyle uyumlu, yeniden çalıştırılabilir.

create table if not exists public.tenancies (
  id             uuid primary key default gen_random_uuid(),
  property_id    text not null references public.properties(id) on delete cascade,
  started_on     date not null,
  ended_on       date,
  status         text not null default 'open' check (status in ('open','closed')),
  rent_start     numeric,
  deposit_start  numeric,
  created_at     timestamptz not null default now(),
  closed_at      timestamptz,
  check (ended_on is null or ended_on >= started_on)
);
create unique index if not exists tenancies_one_open on public.tenancies (property_id) where status = 'open';
create index if not exists tenancies_property on public.tenancies (property_id, started_on);

create table if not exists public.tenancy_members (
  tenancy_id uuid not null references public.tenancies(id) on delete cascade,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  joined_at  timestamptz not null default now(),
  left_at    timestamptz,
  primary key (tenancy_id, user_id)
);
create index if not exists tenancy_members_user on public.tenancy_members (user_id);

/** Dönemin kiracısı mı (politikalar birbirini çağırmasın diye işlev). */
create or replace function public.in_tenancy(tid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.tenancy_members where tenancy_id = tid and user_id = auth.uid())
$$;
/** Dönemin mülkünde yönetim (mülk sahibi ya da ekip) mi. */
create or replace function public.tenancy_staff(tid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.tenancies t where t.id = tid and public.member_role(t.property_id) in ('landlord','agent','accountant','staff'))
$$;
revoke execute on function public.in_tenancy(uuid) from public, anon;
revoke execute on function public.tenancy_staff(uuid) from public, anon;
grant execute on function public.in_tenancy(uuid), public.tenancy_staff(uuid) to authenticated;

alter table public.tenancies enable row level security;
alter table public.tenancy_members enable row level security;
drop policy if exists tenancies_read on public.tenancies;
create policy tenancies_read on public.tenancies for select to authenticated
  using (public.is_admin() or public.tenancy_staff(id) or public.in_tenancy(id));
drop policy if exists tenancy_members_read on public.tenancy_members;
create policy tenancy_members_read on public.tenancy_members for select to authenticated
  using (user_id = (select auth.uid()) or public.is_admin() or public.tenancy_staff(tenancy_id));
grant select on public.tenancies, public.tenancy_members to authenticated;

alter table public.documents add column if not exists tenancy_id uuid references public.tenancies(id) on delete set null;
create index if not exists documents_tenancy on public.documents (tenancy_id);
-- Talebin oluşturulma anı (dönem sınırı gün içinde de doğru çalışsın); eski talepler talep tarihiyle doldurulur.
alter table public.requests add column if not exists created_at timestamptz;
update public.requests set created_at = (req_date::timestamp + interval '12 hours') at time zone 'Europe/Istanbul' where created_at is null;
alter table public.requests alter column created_at set default now();

/** Çağıranın bu mülkteki açık döneminin başlangıcı (kiracı değilse null: sınır yok). Kiracı olup dönemi yoksa bugün (güvenli taraf). */
create or replace function public.tenancy_since(pid text)
returns date language sql stable security definer set search_path = public as $$
  select case when public.member_role(pid) is distinct from 'tenant' then null
    else coalesce((select min(t.started_on) from public.tenancies t join public.tenancy_members m on m.tenancy_id = t.id
                   where t.property_id = pid and t.status = 'open' and m.user_id = auth.uid() and m.left_at is null),
                  (now() at time zone 'Europe/Istanbul')::date) end
$$;
/** Çağıranın açık dönemi (kiracı değilse ya da yoksa null). */
create or replace function public.my_tenancy(pid text)
returns uuid language sql stable security definer set search_path = public as $$
  select t.id from public.tenancies t join public.tenancy_members m on m.tenancy_id = t.id
   where t.property_id = pid and t.status = 'open' and m.user_id = auth.uid() and m.left_at is null
   order by t.started_on limit 1
$$;
/** Kiracının görebileceği ilk an: dönem başlangıcı, ama önceki dönemin kapandığı andan önce değil (aynı gün çıkış ve giriş).
    Kiracı değilse null (sınır yok); kiracı olup dönemi yoksa şimdi (güvenli taraf). */
create or replace function public.tenancy_from(pid text)
returns timestamptz language sql stable security definer set search_path = public as $$
  select case when public.member_role(pid) is distinct from 'tenant' then null
    else coalesce(greatest(public.tenancy_since(pid)::timestamp at time zone 'Europe/Istanbul',
                           (select max(c.closed_at) from public.tenancies c where c.property_id = pid and c.status = 'closed')),
                  public.tenancy_since(pid)::timestamp at time zone 'Europe/Istanbul') end
$$;
/** An kiracının dönemine düşüyor mu (kiracı değilse her zaman doğru). */
create or replace function public.tenancy_at_ok(pid text, ts timestamptz)
returns boolean language sql stable security definer set search_path = public as $$
  select ts is null or public.tenancy_from(pid) is null or ts >= public.tenancy_from(pid)
$$;
/** Ödeme satırı kiracının dönemine düşüyor mu: dönemin başladığı aydan itibaren. Önceki dönemin bittiği ay (çıkış ve giriş aynı ay)
    yalnız yeni dönemde yazılmışsa görünür; önceki kiracının o ayki ödemesi gizli kalır. upd: satırın son yazılma anı. */
create or replace function public.tenancy_month_ok(pid text, mon text, upd timestamptz default now())
returns boolean language sql stable security definer set search_path = public as $$
  select public.tenancy_since(pid) is null
      or (mon >= to_char(public.tenancy_since(pid), 'YYYY-MM')
          and (mon > coalesce((select to_char(max(c.ended_on), 'YYYY-MM') from public.tenancies c where c.property_id = pid and c.status = 'closed'), '')
               or upd >= public.tenancy_from(pid)))
$$;
/** Belge kiracıya görünür mü: mülke ait (döneme bağlı değil) ya da kendi dönemine ait. */
create or replace function public.tenancy_doc_ok(pid text, tid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.member_role(pid) is distinct from 'tenant' or tid is null or tid = public.my_tenancy(pid)
$$;
/** Depodaki dosya kiracıya görünür mü: dönem içinde yüklenmiş ya da mülke ait / kendi dönemine ait bir belgenin dosyası. */
create or replace function public.tenancy_file_ok(pid text, pth text, created timestamptz)
returns boolean language sql stable security definer set search_path = public as $$
  select public.tenancy_from(pid) is null
      or created >= public.tenancy_from(pid)
      or exists (select 1 from public.documents d where d.property_id = pid and d.path in (pth, regexp_replace(pth, '\.k$', ''))
                 and (d.tenancy_id is null or d.tenancy_id = public.my_tenancy(pid)))
$$;
revoke execute on function public.tenancy_since(text) from public, anon;
revoke execute on function public.my_tenancy(text) from public, anon;
revoke execute on function public.tenancy_from(text) from public, anon;
revoke execute on function public.tenancy_at_ok(text, timestamptz) from public, anon;
revoke execute on function public.tenancy_month_ok(text, text, timestamptz) from public, anon;
revoke execute on function public.tenancy_doc_ok(text, uuid) from public, anon;
revoke execute on function public.tenancy_file_ok(text, text, timestamptz) from public, anon;
grant execute on function public.tenancy_since(text), public.my_tenancy(text), public.tenancy_from(text), public.tenancy_at_ok(text, timestamptz), public.tenancy_month_ok(text, text, timestamptz),
  public.tenancy_doc_ok(text, uuid), public.tenancy_file_ok(text, text, timestamptz) to authenticated;

/** Kiracı mülke eklenince: açık döneme katılır; açık dönem yoksa yeni dönem açılır. Başlangıç: sözleşme başlangıcı, ancak önceki
    dönemin bitişinden önce olamaz (eski sözleşme tarihi kalmışsa önceki kiracının kayıtları yeni döneme girmesin). */
create or replace function public.tenancy_on_join()
returns trigger language plpgsql security definer set search_path = public as $$
declare tid uuid; p public.properties; last_end date; st date;
begin
  if new.role <> 'tenant' then return new; end if;
  select id into tid from public.tenancies where property_id = new.property_id and status = 'open';
  if tid is null then
    select * into p from public.properties where id = new.property_id;
    select max(ended_on) into last_end from public.tenancies where property_id = new.property_id and status = 'closed';
    st := coalesce(p.start_date, (now() at time zone 'Europe/Istanbul')::date);
    if last_end is not null and st <= last_end then st := least(last_end + 1, (now() at time zone 'Europe/Istanbul')::date); end if;
    insert into public.tenancies (property_id, started_on, rent_start, deposit_start)
    values (new.property_id, st, p.rent, p.deposit)
    returning id into tid;
  end if;
  insert into public.tenancy_members (tenancy_id, user_id) values (tid, new.user_id)
  on conflict (tenancy_id, user_id) do update set left_at = null;
  return new;
end $$;
revoke execute on function public.tenancy_on_join() from public, anon, authenticated;
drop trigger if exists tenancy_join on public.memberships;
create trigger tenancy_join after insert on public.memberships for each row execute function public.tenancy_on_join();

/** Kiracı mülkten çıkarılınca: dönemden ayrılır; dönemde kimse kalmazsa dönem bugünle kapanır. */
create or replace function public.tenancy_on_leave()
returns trigger language plpgsql security definer set search_path = public as $$
declare tid uuid; today date := (now() at time zone 'Europe/Istanbul')::date;
begin
  if old.role <> 'tenant' then return old; end if;
  select t.id into tid from public.tenancies t join public.tenancy_members m on m.tenancy_id = t.id
   where t.property_id = old.property_id and t.status = 'open' and m.user_id = old.user_id;
  if tid is null then return old; end if;
  update public.tenancy_members set left_at = now() where tenancy_id = tid and user_id = old.user_id;
  if not exists (select 1 from public.tenancy_members where tenancy_id = tid and left_at is null) then
    update public.tenancies set status = 'closed', ended_on = greatest(today, started_on), closed_at = now() where id = tid;
  end if;
  return old;
end $$;
revoke execute on function public.tenancy_on_leave() from public, anon, authenticated;
drop trigger if exists tenancy_leave on public.memberships;
create trigger tenancy_leave after delete on public.memberships for each row execute function public.tenancy_on_leave();

/** Mülk sahibi sözleşme başlangıcını değiştirirse açık dönemin başlangıcı da onu izler (önceki dönemin bitişinden önceye gidemez). */
create or replace function public.tenancy_on_start_change()
returns trigger language plpgsql security definer set search_path = public as $$
declare last_end date;
begin
  if new.start_date is not distinct from old.start_date or new.start_date is null then return new; end if;
  select max(ended_on) into last_end from public.tenancies where property_id = new.id and status = 'closed';
  update public.tenancies set started_on = greatest(new.start_date, coalesce(last_end + 1, new.start_date))
   where property_id = new.id and status = 'open' and (ended_on is null or ended_on >= greatest(new.start_date, coalesce(last_end + 1, new.start_date)));
  return new;
end $$;
revoke execute on function public.tenancy_on_start_change() from public, anon, authenticated;
drop trigger if exists tenancy_start on public.properties;
create trigger tenancy_start after update of start_date on public.properties for each row execute function public.tenancy_on_start_change();

/** Belge yüklenirken açık döneme bağlanır (mülk boşsa mülke ait kalır). */
create or replace function public.document_tenancy()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.tenancy_id is null then
    select id into new.tenancy_id from public.tenancies where property_id = new.property_id and status = 'open';
  end if;
  return new;
end $$;
revoke execute on function public.document_tenancy() from public, anon, authenticated;
drop trigger if exists document_tenancy on public.documents;
create trigger document_tenancy before insert on public.documents for each row execute function public.document_tenancy();

/** Mülk sahibi (ya da karar yetkili ekip): belgeyi mülke ait yapar (sonraki kiracılar da görür) ya da açık döneme bağlar. */
create or replace function public.document_set_general(doc text, general boolean)
returns void language plpgsql security definer set search_path = public as $$
declare d public.documents;
begin
  select * into d from public.documents where id = doc;
  if d.id is null then raise exception 'Belge bulunamadı' using errcode = 'P0002'; end if;
  if not public.member_can(d.property_id, 'decide') then raise exception 'Bu işlem için yetkin yok' using errcode = '42501'; end if;
  update public.documents set tenancy_id = case when general then null
    else (select id from public.tenancies where property_id = d.property_id and status = 'open') end
   where id = doc;
end $$;
revoke execute on function public.document_set_general(text, boolean) from public, anon;
grant execute on function public.document_set_general(text, boolean) to authenticated;

-- Mevcut veri: bugünkü kiracılar ilk dönem (mülk başına tek açık dönem; birden çok kiracı aynı döneme katılır).
do $$
declare r record; tid uuid;
begin
  for r in
    select m.property_id, min(m.created_at) as joined, p.start_date, p.rent, p.deposit
      from public.memberships m join public.properties p on p.id = m.property_id
     where m.role = 'tenant' and not exists (select 1 from public.tenancies t where t.property_id = m.property_id and t.status = 'open')
     group by m.property_id, p.start_date, p.rent, p.deposit
  loop
    insert into public.tenancies (property_id, started_on, rent_start, deposit_start)
    values (r.property_id, least(coalesce(r.start_date, (r.joined at time zone 'Europe/Istanbul')::date), (r.joined at time zone 'Europe/Istanbul')::date), r.rent, r.deposit)
    returning id into tid;
    insert into public.tenancy_members (tenancy_id, user_id, joined_at)
    select tid, m.user_id, m.created_at from public.memberships m where m.property_id = r.property_id and m.role = 'tenant'
    on conflict do nothing;
  end loop;
  -- Belgeler: açık dönemin başlangıcından sonra yüklenenler o döneme ait; öncekiler mülke ait kalır.
  update public.documents d set tenancy_id = t.id
    from public.tenancies t
   where t.property_id = d.property_id and t.status = 'open' and d.tenancy_id is null and d.uploaded_on >= t.started_on;
end $$;

-- Görünürlük: kiracı yalnız kendi döneminin kayıtlarını görür (mülk sahibi ve ekip değişmez).
drop policy if exists payments_select on public.payments;
create policy payments_select on public.payments for select to authenticated
  using (public.is_admin()
         or (public.is_member(property_id)
             and (public.member_role(property_id) = 'tenant' or public.review_ok('payment', property_id, public.pay_ref(kind, month)))
             and public.tenancy_month_ok(property_id, month, updated_at)));
drop policy if exists payments_insert on public.payments;
create policy payments_insert on public.payments for insert to authenticated
  with check (public.member_can(property_id, 'pay') and public.tenancy_month_ok(property_id, month));
drop policy if exists payments_update on public.payments;
create policy payments_update on public.payments for update to authenticated
  using (public.member_can(property_id, 'pay')
         and (public.member_role(property_id) = 'tenant' or public.review_ok('payment', property_id, public.pay_ref(kind, month)))
         and public.tenancy_month_ok(property_id, month, updated_at))
  with check (public.member_can(property_id, 'pay') and public.tenancy_month_ok(property_id, month));

drop policy if exists requests_select on public.requests;
create policy requests_select on public.requests for select to authenticated
  using (public.is_member(property_id) and public.tenancy_at_ok(property_id, created_at));
drop policy if exists requests_update on public.requests;
create policy requests_update on public.requests for update to authenticated
  using (public.member_can(property_id, 'request') and public.tenancy_at_ok(property_id, created_at))
  with check (public.member_can(property_id, 'request'));

drop policy if exists messages_select on public.messages;
create policy messages_select on public.messages for select to authenticated
  using (public.is_member(property_id) and public.member_role(property_id) <> 'accountant'
         and public.tenancy_at_ok(property_id, at)
         and (by_user is null or not exists (select 1 from public.user_blocks b where b.user_id = (select auth.uid()) and b.blocked = messages.by_user)));

drop policy if exists documents_select on public.documents;
create policy documents_select on public.documents for select to authenticated
  using (public.is_admin() or uploaded_by = (select auth.uid())
         or (public.is_member(property_id) and public.review_ok('document', property_id, id) and public.tenancy_doc_ok(property_id, tenancy_id)));

/** Kira geçmişi satırı kiracıya görünür mü: dönem başladığında geçerli olan kira ve sonrası. */
create or replace function public.tenancy_rent_ok(pid text, f date)
returns boolean language sql stable security definer set search_path = public as $$
  select public.tenancy_since(pid) is null or f >= coalesce(
    (select max(h.from_date) from public.rent_history h where h.property_id = pid and h.from_date <= public.tenancy_since(pid)),
    public.tenancy_since(pid))
$$;
revoke execute on function public.tenancy_rent_ok(text, date) from public, anon;
grant execute on function public.tenancy_rent_ok(text, date) to authenticated;
drop policy if exists rent_history_select on public.rent_history;
create policy rent_history_select on public.rent_history for select to authenticated
  using (public.is_member(property_id) and public.tenancy_rent_ok(property_id, from_date));

-- Depodaki dosyalar: kiracı yalnız dönemi içinde yüklenen ya da kendisine görünen belgenin dosyasını okur.
drop policy if exists evim_read on storage.objects;
create policy evim_read on storage.objects for select to authenticated
  using (bucket_id = 'evim' and (public.is_admin() or owner = (select auth.uid())
    or ((storage.foldername(name))[1] !~* '^(site|hukuk)-'
        and public.is_member((storage.foldername(name))[1])
        and public.file_review_ok(storage.objects.name)
        and public.tenancy_file_ok((storage.foldername(name))[1], storage.objects.name, storage.objects.created_at))));

/** Kira geçmişi belgesi: yalnız kiracının kendi dönemindeki onaylı ödemeler girer. */
create or replace function public.create_rent_certificate(pid text, from_month text, to_month text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare p public.properties; me public.profiles; landlord text; rows jsonb; c text; d jsonb; n int; ontime int; total numeric; since text;
begin
  if auth.uid() is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.member_role(pid) is distinct from 'tenant' then raise exception 'Yalnız mülkün kiracısı belge alabilir' using errcode = '42501'; end if;
  if from_month !~ '^\d{4}-\d{2}$' or to_month !~ '^\d{4}-\d{2}$' or from_month > to_month then
    raise exception 'Dönem geçersiz' using errcode = '22023';
  end if;
  since := to_char(public.tenancy_since(pid), 'YYYY-MM');
  if from_month < since then from_month := since; end if;
  if from_month > to_month then raise exception 'Dönem kiracılığından önce' using errcode = '22023'; end if;
  select * into p from public.properties where id = pid;
  select * into me from public.profiles where id = auth.uid();
  select public.short_name(pr.name) into landlord from public.profiles pr where pr.id = p.owner_id;
  select coalesce(jsonb_agg(jsonb_build_object('month', y.month, 'amount', y.amount, 'paid_on', y.paid_on,
           'on_time', y.paid_on is not null and y.paid_on <= (to_date(y.month, 'YYYY-MM') + (least(greatest(coalesce(p.due_day, 1), 1), 28) - 1)))
           order by y.month), '[]'::jsonb),
         count(*), count(*) filter (where y.paid_on is not null and y.paid_on <= (to_date(y.month, 'YYYY-MM') + (least(greatest(coalesce(p.due_day, 1), 1), 28) - 1))),
         coalesce(sum(y.amount), 0)
    into rows, n, ontime, total
    from public.payments y
   where y.property_id = pid and y.kind = 'kira' and y.status = 'approved' and y.month between from_month and to_month;
  d := jsonb_build_object('tenant', me.name, 'property', p.name, 'addr', p.addr, 'landlord', landlord,
         'from', from_month, 'to', to_month, 'rows', rows, 'months', n, 'on_time', ontime, 'total', total, 'issued_at', now());
  c := upper(substr(md5(gen_random_uuid()::text), 1, 10));
  insert into public.rent_certificates (code, property_id, tenant_id, from_month, to_month, data) values (c, pid, auth.uid(), from_month, to_month, d);
  return jsonb_build_object('code', c, 'data', d);
end $$;
grant execute on function public.create_rent_certificate(text, text, text) to authenticated;

-- ===== migration: 20261129151132_site_donemi.sql =====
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

-- ===== migration: 20261129153247_donemi_kapat.sql =====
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

-- ===== migration: 20261129165742_arsiv_silme.sql =====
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

-- ===== migration: 20261129211848_kira_karnesi.sql =====
-- kira karnesi (Aşama 4)
-- Kiracılık dönemi kapanınca dönemin her kiracısına bir "kira karnesi" oluşur. Karne kiracıya aittir: yalnız kiracı görür, kodunu
-- yalnız kiracı bilir ve isterse paylaşır (anahtar.io/belge?kod=…, verify_rent_certificate). Mülk sahibi karneyi görmez, paylaşamaz (KVKK).
-- İçerik yalnız gerçeklerdir, mülk sahibinin yorumu YOKTUR:
--   * kiralama dönemi; dönem içindeki onaylı kira ödemeleri (ödenen ay, zamanında ödenen ay ve oranı, gecikmeli ödemelerin ortalama gecikmesi);
--   * depozito sonucu: alınan, mülk sahibinin kaydettiği iade ve kesintiler (iade kaydı yoksa "kayıt yok"); hesaplama yapılmaz.
-- Oluşma: dönem kapanınca (tenancy_close ya da son kiracının çıkarılması) tetikleyiciyle; kiracıya bir kez e-posta (mail_outbox 'kira_karnesi').
-- Daha önce kapanmış dönemlerde kiracı arşivini açınca isteğe bağlı oluşur (tenancy_karne); bunlara e-posta gitmez.
-- Karne arşiv silindiğinde (1 yıl + 30 gün) silinmez: kiracının kendi belgesidir, dosya ya da dekont içermez.
-- Mevcut "kira geçmişi belgesi" (create_rent_certificate) değişmez; tablo ortak, tür sütunuyla ayrılır.
-- Yeni sütunlar, işlevler ve tetikleyici; eski istemciyle uyumlu, yeniden çalıştırılabilir.

alter table public.rent_certificates add column if not exists kind text not null default 'belge';
alter table public.rent_certificates drop constraint if exists rent_certificates_kind_check;
alter table public.rent_certificates add constraint rent_certificates_kind_check check (kind in ('belge', 'karne'));
alter table public.rent_certificates add column if not exists tenancy_id uuid references public.tenancies(id) on delete set null;
create unique index if not exists rent_certificates_karne on public.rent_certificates (tenancy_id, tenant_id) where kind = 'karne';

alter table public.mail_outbox drop constraint if exists mail_outbox_kind_check;
alter table public.mail_outbox add constraint mail_outbox_kind_check
  check (kind in ('account_deleted', 'plan_choice', 'org_master_invite', 'investor_report', 'admin_message', 'havale_bilgi', 'aidat_ozet', 'duyuru', 'kira_karnesi'));

/** İç işlev: karnenin içeriği (kapalı dönem, tek kiracı). Ay aralığı tenancy_archive ile aynıdır (önceki dönemin bitişinden sonra). */
create or replace function public.karne_data(tid uuid, uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t public.tenancies; p public.properties; me public.profiles; landlord text; prev date; fm text; um text;
        rows jsonb; n int; ontime int; late int; avgd numeric; total numeric; taken numeric; refunded numeric; refunded_on text; deducted numeric; st text;
begin
  select * into t from public.tenancies where id = tid;
  select * into p from public.properties where id = t.property_id;
  select * into me from public.profiles where id = uid;
  select public.short_name(pr.name) into landlord from public.profiles pr where pr.id = p.owner_id;
  select max(c.ended_on) into prev from public.tenancies c where c.property_id = t.property_id and c.status = 'closed' and c.ended_on < t.started_on;
  fm := greatest(to_char(t.started_on, 'YYYY-MM'), coalesce(to_char(prev + 1, 'YYYY-MM'), ''));
  um := to_char(coalesce(t.ended_on, (now() at time zone 'Europe/Istanbul')::date), 'YYYY-MM');
  with y as (
    select x.month, x.amount, x.paid_on, x.paid_on - (to_date(x.month, 'YYYY-MM') + (least(greatest(coalesce(p.due_day, 1), 1), 28) - 1)) as delay
      from public.payments x
     where x.property_id = t.property_id and x.kind = 'kira' and x.status = 'approved' and x.month between fm and um
  )
  select coalesce(jsonb_agg(jsonb_build_object('month', y.month, 'amount', y.amount, 'paid_on', y.paid_on,
           'on_time', y.paid_on is not null and y.delay <= 0, 'delay', greatest(coalesce(y.delay, 0), 0)) order by y.month), '[]'::jsonb),
         count(*), count(*) filter (where y.paid_on is not null and y.delay <= 0), count(*) filter (where y.delay > 0),
         round(avg(y.delay) filter (where y.delay > 0), 1), coalesce(sum(y.amount), 0)
    into rows, n, ontime, late, avgd, total
    from y;
  taken := nullif(coalesce(t.deposit_start, 0), 0);
  if jsonb_typeof(t.move_out -> 'refunded') = 'object' then
    refunded := (t.move_out -> 'refunded' ->> 'amount')::numeric;
    refunded_on := t.move_out -> 'refunded' ->> 'date';
  end if;
  select coalesce(sum((d ->> 'amount')::numeric), 0) into deducted
    from jsonb_array_elements(case when jsonb_typeof(t.move_out -> 'deductions') = 'array' then t.move_out -> 'deductions' else '[]'::jsonb end) d;
  st := case when taken is null then 'yok' when refunded is null then 'kayit_yok' when deducted > 0 then 'kesinti' else 'iade' end;
  return jsonb_build_object('type', 'karne', 'tenant', me.name, 'property', p.name, 'addr', p.addr, 'landlord', landlord,
    'started_on', t.started_on, 'ended_on', t.ended_on, 'from', fm, 'to', um,
    'rows', rows, 'months', n, 'on_time', ontime, 'on_time_rate', case when n > 0 then round(100.0 * ontime / n) end,
    'late', late, 'avg_delay', avgd, 'total', total,
    'deposit', jsonb_build_object('status', st, 'taken', taken, 'refunded', refunded, 'refunded_on', refunded_on, 'deducted', deducted),
    'issued_at', now());
end $$;
revoke execute on function public.karne_data(uuid, uuid) from public, anon, authenticated;

/** İç işlev: kiracının karnesini oluşturur (varsa olanı döner). send: kiracıya bir kez e-posta. Döner: doğrulama kodu. */
create or replace function public.karne_issue(tid uuid, uid uuid, send boolean default false)
returns text language plpgsql security definer set search_path = public as $$
declare t public.tenancies; c text; d jsonb; em text; pr public.profiles;
begin
  select code into c from public.rent_certificates where tenancy_id = tid and tenant_id = uid and kind = 'karne';
  if c is not null then return c; end if;
  select * into t from public.tenancies where id = tid;
  if t.id is null or t.status <> 'closed' then return null; end if;
  if not exists (select 1 from public.tenancy_members m where m.tenancy_id = tid and m.user_id = uid) then return null; end if;
  d := public.karne_data(tid, uid);
  c := upper(substr(md5(gen_random_uuid()::text), 1, 10));
  insert into public.rent_certificates (code, property_id, tenant_id, from_month, to_month, data, kind, tenancy_id)
  values (c, t.property_id, uid, d ->> 'from', d ->> 'to', d, 'karne', tid)
  on conflict do nothing;
  select code into c from public.rent_certificates where tenancy_id = tid and tenant_id = uid and kind = 'karne';
  if send and c is not null then
    select email into em from auth.users where id = uid;
    select * into pr from public.profiles where id = uid;
    if em is not null then
      insert into public.mail_outbox (kind, to_email, lang, data, dedupe)
      values ('kira_karnesi', em, coalesce(nullif(pr.settings ->> 'lang', ''), nullif(pr.lang, ''), 'tr'),
              jsonb_build_object('name', pr.name, 'property', d ->> 'property', 'code', c, 'started_on', d ->> 'started_on', 'ended_on', d ->> 'ended_on',
                                 'months', d -> 'months', 'on_time_rate', d -> 'on_time_rate', 'avg_delay', d -> 'avg_delay', 'deposit', d -> 'deposit'),
              'karne-' || c)
      on conflict do nothing;
    end if;
  end if;
  return c;
end $$;
revoke execute on function public.karne_issue(uuid, uuid, boolean) from public, anon, authenticated;

/** Dönem kapanınca dönemin her kiracısına karne ve bir kez e-posta. Karne oluşmazsa dönemin kapanması engellenmez. */
create or replace function public.tenancy_karne_on_close()
returns trigger language plpgsql security definer set search_path = public as $$
declare m record;
begin
  if new.status = 'closed' and old.status is distinct from 'closed' then
    for m in select user_id from public.tenancy_members where tenancy_id = new.id loop
      begin
        perform public.karne_issue(new.id, m.user_id, true);
      exception when others then
        raise warning 'kira karnesi oluşturulamadı (%): %', new.id, sqlerrm;
      end;
    end loop;
  end if;
  return new;
end $$;
revoke execute on function public.tenancy_karne_on_close() from public, anon, authenticated;
drop trigger if exists tenancy_karne_on_close on public.tenancies;
create trigger tenancy_karne_on_close after update of status on public.tenancies
  for each row execute function public.tenancy_karne_on_close();

/** Kiracı: kapalı döneminin karnesi (yoksa oluşturulur, e-posta gitmez). Dönemin kiracısı değilse ya da dönem açıksa null. */
create or replace function public.tenancy_karne(tid uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c text;
begin
  if auth.uid() is null then return null; end if;
  if not exists (select 1 from public.tenancy_members m where m.tenancy_id = tid and m.user_id = auth.uid()) then return null; end if;
  c := public.karne_issue(tid, auth.uid(), false);
  if c is null then return null; end if;
  return (select data || jsonb_build_object('code', code) from public.rent_certificates where code = c);
end $$;
revoke execute on function public.tenancy_karne(uuid) from public, anon;
grant execute on function public.tenancy_karne(uuid) to authenticated;

-- ===== migration: 20261129223858_borc_devri.sql =====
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

-- ===== migration: 20261130044041_malik_degisimi.sql =====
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

-- ===== migration: 20261201102409_ticari_cikis.sql =====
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

-- ===== migration: 20261212171405_odeme_gunu_ay_sonu.sql =====
-- Ödeme günü 1–31, "31" = ayın son günü; AVM, depo ve GYO'da kurum geneli kira ve ortak gider günü.
--
-- 1. Ödeme günü artık 29, 30 ve 31 olabilir. O ayda o gün yoksa vade ayın son günüdür (30 → Şubat'ta 28/29; 31 → her ayın son günü).
--    Hesap tek yerde: public.due_in(ay, gün). Mülk sahibi hatırlatmaları, kira belgesi, kira karnesi, yönetim göstergeleri ve otomatik
--    tahakkuk bunu kullanır (önceden 29+ gün ya hata verirdi ya ertesi aya taşardı; bu yüzden sınır 28'di).
-- 2. site_auto.rent_due_day: AVM, depo ve GYO'da kurumun kira ödeme günü. Birimin sözleşmesinde gün yoksa bu gün kullanılır.
--    Ticari kurumda site_auto.due_day ortak gider (aidat) günüdür; yalnız rent_due_day girilmişse (yeni panelden kaydedilmişse) kullanılır,
--    böylece bugün açık olan kurumlarda ortak gider vadesi değişmez (eskiden olduğu gibi kira günüyle aynı kalır).
-- 3. site_units.aidat_due_day: birimin kendi ortak gider günü (boşsa kurumun günü, o da yoksa kira günü).
-- Yalnız sütun ekler, sınır kuralını genişletir ve işlevleri yeniler: eski kodla uyumlu, yeniden çalıştırılabilir.

/** Ayın (YYYY-AA) ödeme günü: gün o ayda yoksa ayın son günü; boş ya da 1'den küçükse ayın 1'i. */
create or replace function public.due_in(month text, day int)
returns date language sql stable set search_path = public as $$
  select (to_date(month, 'YYYY-MM')
          + (least(greatest(coalesce(day, 1), 1),
                   extract(day from (to_date(month, 'YYYY-MM') + interval '1 month' - interval '1 day'))::int) - 1))::date
$$;

alter table public.properties drop constraint if exists properties_due_day_check;
alter table public.properties add constraint properties_due_day_check check (due_day between 1 and 31);
alter table public.site_units drop constraint if exists site_units_due_day_check;
alter table public.site_units add constraint site_units_due_day_check check (due_day is null or due_day between 1 and 31);
alter table public.site_auto drop constraint if exists site_auto_due_day_check;
alter table public.site_auto add constraint site_auto_due_day_check check (due_day between 1 and 31);

alter table public.site_auto add column if not exists rent_due_day int;
alter table public.site_auto drop constraint if exists site_auto_rent_due_day_check;
alter table public.site_auto add constraint site_auto_rent_due_day_check check (rent_due_day is null or rent_due_day between 1 and 31);
alter table public.site_units add column if not exists aidat_due_day int;
alter table public.site_units drop constraint if exists site_units_aidat_due_day_check;
alter table public.site_units add constraint site_units_aidat_due_day_check check (aidat_due_day is null or aidat_due_day between 1 and 31);

/** Otomatik tahakkuk: sitede o ayın aidatı (aidatı tanımlı her daire); AVM, depo ve GYO'da kiracısı olan ve sözleşmesi süren
    birimlerin kirası ve ortak gideri. Vade: kira için birimin günü, yoksa kurumun kira günü; ortak gider için birimin ortak gider günü,
    yoksa kurumun ortak gider günü, yoksa kira günü. Aynı ay için ikinci çalıştırma bir şey eklemez. */
create or replace function public.site_auto_run(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare a record; m text := to_char(today, 'YYYY-MM'); m0 date := date_trunc('month', today)::date;
        m1 date := (date_trunc('month', today) + interval '1 month' - interval '1 day')::date; n int := 0; k int; missing boolean;
begin
  for a in select s.*, o.sector, o.modules from public.site_auto s join public.organizations o on o.id = s.org_id and o.status = 'active'
           where s.enabled and o.sector in ('site','avm','depo','gyo') and extract(day from today) >= s.run_day
             and coalesce(s.last_month, '') < m and m >= coalesce(s.start_month, m) loop
    missing := false;
    if a.sector = 'site' then
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on)
      select a.org_id, u.id, m, 'aidat', '', u.aidat,
             public.due_in(case when a.due_day < a.run_day then to_char(m0 + interval '1 month', 'YYYY-MM') else m end, a.due_day)
      from public.site_units u where u.org_id = a.org_id and u.aidat > 0
      on conflict (unit_id, month, kind, title) do nothing;
      get diagnostics k = row_count;
      n := n + k;
    else
      -- Kiracısı olan ve sözleşmesi bu ay süren birimler.
      create temporary table if not exists _auto_units (id uuid, rent numeric, currency text, rate numeric, mult numeric, aidat numeric, due date) on commit drop;
      alter table _auto_units add column if not exists aidat_due date;
      truncate _auto_units;
      insert into _auto_units (id, rent, currency, rate, mult, aidat, due, aidat_due)
      select u.id, u.rent, u.currency, public.fx_rate(u.currency, today),
             case when u.vat then 1.2 when u.stopaj then 0.8 else 1 end, u.aidat,
             case when coalesce(u.due_day, a.rent_due_day) is not null then public.due_in(m, coalesce(u.due_day, a.rent_due_day)) end,
             case when coalesce(u.aidat_due_day, case when a.rent_due_day is not null then a.due_day end) is not null
                  then public.due_in(m, coalesce(u.aidat_due_day, case when a.rent_due_day is not null then a.due_day end)) end
      from public.site_units u
      where u.org_id = a.org_id
        and (u.lease_start is null or u.lease_start <= m1) and (u.lease_end is null or u.lease_end >= m0)
        and (exists (select 1 from public.site_residents r where r.unit_id = u.id and r.role = 'kiraci')
             or exists (select 1 from public.properties p join public.memberships mb on mb.property_id = p.id and mb.role = 'tenant' where p.site_unit_id = u.id));
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, currency, fx, orig_amount, due_on)
      select a.org_id, x.id, m, 'kira', '', round(x.rent * x.rate * x.mult, 2), x.currency,
             case when x.currency <> 'TRY' then x.rate end, case when x.currency <> 'TRY' then x.rent end, x.due
      from _auto_units x where x.rent > 0 and x.rate is not null
      on conflict (unit_id, month, kind, title) do nothing;
      get diagnostics k = row_count;
      n := n + k;
      if 'ortak_gider' = any(a.modules) then
        insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on)
        select a.org_id, x.id, m, 'ortak_gider', '', x.aidat, coalesce(x.aidat_due, x.due) from _auto_units x where x.aidat > 0
        on conflict (unit_id, month, kind, title) do nothing;
        get diagnostics k = row_count;
        n := n + k;
      end if;
      missing := exists (select 1 from _auto_units x where x.rent > 0 and x.rate is null);
    end if;
    -- Kuru henüz olmayan dövizli birim varsa ay kapanmaz; iş ertesi gün yalnız eksikleri yazar.
    if not missing then update public.site_auto set last_month = m where org_id = a.org_id; end if;
  end loop;
  return n;
end $$;
revoke execute on function public.site_auto_run(date) from public, anon, authenticated;

-- Aşağıdaki işlevler önceki tanımlarının aynısıdır; vade hesabı public.due_in'e geçti. daily_reminders'ta ayrıca gecikme, bu ayın
-- vadesi henüz gelmediyse geçen ayın kirasına bakar: ayın son günü vadeli kiranın gecikmesi ancak ertesi ay görülür (önceden 28 vadeli
-- kiranın Şubat gecikmesi de bu yüzden hiç bildirilmiyordu). Geciken kira, bir sonraki vadeye kadar haftada bir hatırlatılır.

create or replace function public.daily_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare
  p      public.properties;
  mb     public.memberships;
  s      jsonb;
  mkey   text := to_char(today, 'YYYY-MM');
  due    date;
  paid   text;
  soon   date;   -- yaklaşan vade: bu ayın vadesi geçtiyse gelecek ayınki (ayın 1'i vadeli kira için ay sonunda hatırlatma)
  spaid  text;
  lkey   text;   -- gecikmesi bakılan ay: bu ayın vadesi henüz gelmediyse geçen ay (ay sonu vadeli kiranın gecikmesi ertesi ay görünür)
  ldue   date;
  lpaid  text;
  n      int := 0;
  before int;
begin
  select count(*) into before from public.notifications;

  for p in select * from public.properties loop
    continue when p.start_date > today;                      -- sözleşme henüz başlamadı
    due := public.due_in(to_char(today, 'YYYY-MM'), p.due_day);
    -- İlk ayda vade, sözleşme başlangıcından önceye düşmez (yeni eklenen mülk için "kira gecikti" gitmez).
    if to_char(p.start_date, 'YYYY-MM') = mkey and p.start_date > due then due := p.start_date; end if;
    select status into paid from public.payments where property_id = p.id and month = mkey and kind = 'kira';
    if today > due then lkey := mkey; ldue := due; lpaid := paid;
    else
      lkey := to_char(today - interval '1 month', 'YYYY-MM');
      ldue := public.due_in(lkey, p.due_day);
      if to_char(p.start_date, 'YYYY-MM') = lkey and p.start_date > ldue then ldue := p.start_date; end if;
      if to_char(p.start_date, 'YYYY-MM') > lkey then ldue := null; end if;   -- geçen ay sözleşme yoktu
      select status into lpaid from public.payments where property_id = p.id and month = lkey and kind = 'kira';
    end if;
    soon := case when due >= today then due
                 else public.due_in(to_char(today + interval '1 month', 'YYYY-MM'), p.due_day) end;
    select status into spaid from public.payments where property_id = p.id and month = to_char(soon, 'YYYY-MM') and kind = 'kira';

    for mb in select * from public.memberships where property_id = p.id loop
      select settings into s from public.profiles where id = mb.user_id;

      -- Ayarlardan kapatılan hatırlatma türleri atlanır (varsayılan açık).
      -- Kira günü yaklaşıyor: kiracıya ve mülk sahibine (ödeme henüz yoksa).
      if spaid is null and coalesce((s ->> 'remindRent')::boolean, true)
         and soon - today = coalesce((s ->> 'rentDays')::int, 3) and soon <= p.contract_end then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id,
                case when mb.role = 'tenant' then 'Kira günü yaklaşıyor' else p.name || ': kira günü yaklaşıyor' end,
                case when mb.role = 'tenant'
                     then p.name || ': ' || public.fmt_tl(p.rent) || ', son gün ' || to_char(soon, 'DD.MM.YYYY') || '.'
                     else public.fmt_tl(p.rent) || ' kira ' || to_char(soon, 'DD.MM.YYYY') || ' tarihinde ödenecek; henüz dekont yok.' end,
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'rent-soon-' || p.id)
        on conflict do nothing;
      end if;

      -- Kira günü (kiracı; ödeme henüz yoksa)
      if mb.role = 'tenant' and paid is null and due = today and coalesce((s ->> 'remindRent')::boolean, true) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, 'Bugün kira günü', p.name || ': ' || public.fmt_tl(p.rent) || '. Ödeyince dekontu yükle.',
                '#/kiraci/odemeler', 'rent-due-' || p.id)
        on conflict do nothing;
      end if;

      -- Kira gecikti: vadeden sonraki gün ve ardından haftada bir, iki tarafa
      if ldue is not null and (lpaid is null or lpaid = 'rejected') and today > ldue and (today - ldue) % 7 = 1
         and coalesce((s ->> 'lateNotice')::boolean, true) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id,
                case when mb.role = 'tenant' then 'Kira gecikti' else p.name || ': kira gecikti' end,
                to_char(ldue, 'DD.MM.YYYY') || ' vadeli kira ' || (today - ldue) || ' gündür ödenmedi.',
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'rent-late-' || p.id)
        on conflict do nothing;
      end if;

      -- Sözleşme yenileme
      if coalesce((s ->> 'remindRenew')::boolean, true)
         and p.contract_end - today in (coalesce((s ->> 'renewDays')::int, 60), 30, 7) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, p.name || ': sözleşme yenileme',
                'Sözleşme ' || to_char(p.contract_end, 'DD.MM.YYYY') || ' tarihinde yenileniyor (' || (p.contract_end - today) || ' gün).',
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'renew-' || p.id)
        on conflict do nothing;
      end if;

      -- DASK (ev sahibi)
      if mb.role = 'landlord' and p.dask is not null and coalesce((s ->> 'remindIns')::boolean, true)
         and p.dask - today in (coalesce((s ->> 'insDays')::int, 30), 7) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, p.name || ': DASK yenileme',
                'Poliçe ' || to_char(p.dask, 'DD.MM.YYYY') || ' tarihinde bitiyor.',
                '#/mulk-sahibi/mulk/' || p.id || '/belge', 'dask-' || p.id)
        on conflict do nothing;
      end if;
    end loop;
  end loop;

  -- Tahliye taahhütnamesi tarihleri
  insert into public.notifications (user_id, property_id, title, body, url, tag)
  select m.user_id, d.property_id, 'Tahliye tarihi yaklaşıyor',
         'Taahhütnamedeki tarih: ' || to_char(d.until, 'DD.MM.YYYY'),
         case when m.role = 'tenant' then '#/kiraci/belgeler' else '#/mulk-sahibi/mulk/' || d.property_id || '/belge' end,
         'evict-' || d.id
  from public.documents d
  join public.memberships m on m.property_id = d.property_id
  left join public.profiles pr on pr.id = m.user_id
  where d.cat = 'Tahliye taahhütnamesi' and d.until is not null
    and coalesce((pr.settings ->> 'remindEvict')::boolean, true)
    and d.until - today in (coalesce((pr.settings ->> 'evictDays')::int, 90), 30, 7)
  on conflict do nothing;

  select count(*) - before into n from public.notifications;
  return n;
end $$;
revoke execute on function public.daily_reminders(date) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.admin_kpis(days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  d int := least(greatest(days, 1), 365);
  res jsonb;
begin
  if not public.is_admin() then raise exception 'Yönetici yetkisi gerekli' using errcode = '42501'; end if;
  with owners as (
    -- Mağaza test (sandbox) satın alımları erişim verir (access_state) ama ödeyen/gelir sayımına girmez: o hesaplar "abone değil" sayılır.
    select p.id,
           case when exists (select 1 from public.subscriptions sx where sx.user_id = p.id and sx.environment = 'sandbox')
                then public.access_state(p.id) || jsonb_build_object('subscribed', false, 'plan', null)
                else public.access_state(p.id) end a,
           exists (select 1 from public.activity x where x.actor = p.id and x.at > now() - interval '30 days') active
    from public.profiles p where p.role = 'landlord'
  )
  select jsonb_build_object(
    'days', d,
    'users', (select jsonb_build_object('total', count(*), 'landlords', count(*) filter (where role = 'landlord'),
                                        'tenants', count(*) filter (where role = 'tenant'), 'team', count(*) filter (where role = 'team'))
              from public.profiles),
    'signups', jsonb_build_object(
       'period', (select count(*) from public.profiles where created_at > now() - make_interval(0, 0, 0, d)),
       'prev', (select count(*) from public.profiles where created_at <= now() - make_interval(0, 0, 0, d)
                                                       and created_at > now() - make_interval(0, 0, 0, 2 * d))),
    'owners', (select jsonb_build_object('total', count(*),
                 'paying', count(*) filter (where (a ->> 'subscribed')::boolean),
                 'trial', count(*) filter (where (a ->> 'inTrial')::boolean),
                 'expiring', count(*) filter (where (a ->> 'inTrial')::boolean and (a ->> 'trialEnds')::timestamptz < now() + interval '7 days'),
                 'active', count(*) filter (where active),
                 'lapsed', count(*) filter (where not (a ->> 'access')::boolean)) from owners),
    'plans', (select coalesce(jsonb_object_agg(plan, n), '{}'::jsonb) from
               (select a ->> 'plan' plan, count(*) n from owners where (a ->> 'subscribed')::boolean group by 1) x),
    'billingIssues', (select count(*) from public.subscriptions where billing_issue and coalesce(environment, '') <> 'sandbox'),
    'cancelling', (select count(*) from public.subscriptions where active and not will_renew and store <> 'admin' and coalesce(environment, '') <> 'sandbox'),
    'units', jsonb_build_object('total', (select count(*) from public.properties),
                                'connected', (select count(distinct property_id) from public.memberships where role = 'tenant')),
    'rent', jsonb_build_object(
       'month', (select coalesce(sum(amount), 0) from public.payments where kind = 'kira' and status in ('approved','partial') and month = to_char(now(), 'YYYY-MM')),
       'prevMonth', (select coalesce(sum(amount), 0) from public.payments where kind = 'kira' and status in ('approved','partial') and month = to_char(now() - interval '1 month', 'YYYY-MM'))),
    'supportOpen', (select count(*) from public.support_requests where status = 'open'),
    -- Aktivasyon hunisi: mülk sahibi → mülk ekledi → kiracı bağlandı → onaylı ödeme aldı.
    'funnel', (select jsonb_build_object(
       'owners', count(*),
       'withProperty', count(*) filter (where exists (select 1 from public.properties pr where pr.owner_id = o.id)),
       'withTenant', count(*) filter (where exists (select 1 from public.properties pr join public.memberships m on m.property_id = pr.id
                                                     where pr.owner_id = o.id and m.role = 'tenant')),
       'withPayment', count(*) filter (where exists (select 1 from public.properties pr join public.payments pa on pa.property_id = pr.id
                                                      where pr.owner_id = o.id and pa.status in ('approved','partial'))))
       from public.profiles o where o.role = 'landlord'),
    -- Etkin kullanıcı: son 7 / 30 günde en az bir işlem yapan (mülk sahibi, kiracı, ekip).
    'activeUsers', jsonb_build_object(
       'week', (select count(distinct actor) from public.activity where at > now() - interval '7 days'),
       'month', (select count(distinct actor) from public.activity where at > now() - interval '30 days')),
    -- Kiracı davetleri: dönemde oluşturulan ve kabul edilen.
    'invites', jsonb_build_object(
       'created', (select count(*) from public.invites where role = 'tenant' and created_at > now() - make_interval(0, 0, 0, d)),
       'accepted', (select count(*) from public.invites where role = 'tenant' and accepted_at > now() - make_interval(0, 0, 0, d))),
    -- Arıza / tadilat talepleri.
    'requests', jsonb_build_object(
       'open', (select count(*) from public.requests where status < 3),
       'done', (select count(*) from public.requests where status = 3),
       'period', (select count(*) from public.requests where req_date > current_date - d)),
    -- Geçen ayın ödemeleri: vadesinde (ödeme günü ≤ vade günü) ya da geç.
    'punctuality', (select jsonb_build_object(
       'onTime', count(*) filter (where pa.paid_on <= public.due_in(pa.month, pr.due_day)),
       'late', count(*) filter (where pa.paid_on > public.due_in(pa.month, pr.due_day)))
       from public.payments pa join public.properties pr on pr.id = pa.property_id
       where pa.kind = 'kira' and pa.status in ('approved','partial') and pa.paid_on is not null and pa.month = to_char(now() - interval '1 month', 'YYYY-MM')),
    'series', (select coalesce(jsonb_agg(jsonb_build_object('d', g::date,
                 'landlords', (select count(*) from public.profiles where role = 'landlord' and created_at::date = g::date),
                 'tenants', (select count(*) from public.profiles where role <> 'landlord' and created_at::date = g::date)) order by g), '[]'::jsonb)
               from generate_series(current_date - (d - 1), current_date, interval '1 day') g),
    -- Kurum kiraları (AVM, depo, GYO, site): tahsil edilen kira ve ciro farkı (tahakkukta TL'ye çevrilmiş tutar).
    'orgRent', jsonb_build_object(
       'month', (select public.admin_collected(array['kira','ciro'], to_char(now(), 'YYYY-MM'))),
       'prevMonth', (select public.admin_collected(array['kira','ciro'], to_char(now() - interval '1 month', 'YYYY-MM')))),
    -- Aidat hacmi: bireysel mülklerin onaylı aidat ödemeleri + sitelerde tahsil edilen aidat (yakıt, demirbaş, özel toplama dahil).
    'aidat', jsonb_build_object(
       'month', (select coalesce(sum(amount), 0) from public.payments where kind = 'aidat' and status in ('approved','partial') and month = to_char(now(), 'YYYY-MM')),
       'prevMonth', (select coalesce(sum(amount), 0) from public.payments where kind = 'aidat' and status in ('approved','partial') and month = to_char(now() - interval '1 month', 'YYYY-MM')),
       'siteMonth', (select public.admin_collected(array['aidat','yakit','demirbas','ozel'], to_char(now(), 'YYYY-MM'))),
       'sitePrev', (select public.admin_collected(array['aidat','yakit','demirbas','ozel'], to_char(now() - interval '1 month', 'YYYY-MM')))),
    -- Tahmini gelirin tabanı: ödeyen mülk sahipleri paket, dönem (aylık / yıllık) ve mülk adedine göre (fiyat uygulamada).
    'revenueBase', (select coalesce(jsonb_agg(x), '[]'::jsonb) from (
       -- Adet: yöneticinin verdiği pakette subscriptions.units, mağaza ürününde kimlikteki sayı ("bes_5_yillik"), yoksa 1.
       select o.a ->> 'plan' as plan, coalesce(sb.product_id, '') ~* '(yillik|yearly|annual)' as yearly, count(*) as owners,
              sum(greatest(coalesce(sb.units, (regexp_match(coalesce(sb.product_id, ''), '_([0-9]+)_(aylik|yillik)'))[1]::int, 1), 1)) as units
       from owners o left join public.subscriptions sb on sb.user_id = o.id
       where (o.a ->> 'subscribed')::boolean group by 1, 2) x),
    -- Kurumlar: sayı, sektör dağılımı, yönetilen birim (site dairesi, mağaza, depo) ve sözleşmedeki adet.
    'orgs', (select jsonb_build_object(
       'total', count(*), 'active', count(*) filter (where status = 'active'),
       'bySector', (select coalesce(jsonb_object_agg(sector, n), '{}'::jsonb) from (select sector, count(*) n from public.organizations group by 1) s),
       'units', (select count(*) from public.site_units),
       'contracted', coalesce(sum(units), 0),
       'ending', count(*) filter (where contract_until is not null and contract_until < current_date + 60)) from public.organizations)
  ) into res;
  return res;
end $function$;

create or replace function public.create_rent_certificate(pid text, from_month text, to_month text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare p public.properties; me public.profiles; landlord text; rows jsonb; c text; d jsonb; n int; ontime int; total numeric; since text;
begin
  if auth.uid() is null then raise exception 'Oturum açılmamış' using errcode = '42501'; end if;
  if public.member_role(pid) is distinct from 'tenant' then raise exception 'Yalnız mülkün kiracısı belge alabilir' using errcode = '42501'; end if;
  if from_month !~ '^\d{4}-\d{2}$' or to_month !~ '^\d{4}-\d{2}$' or from_month > to_month then
    raise exception 'Dönem geçersiz' using errcode = '22023';
  end if;
  since := to_char(public.tenancy_since(pid), 'YYYY-MM');
  if from_month < since then from_month := since; end if;
  if from_month > to_month then raise exception 'Dönem kiracılığından önce' using errcode = '22023'; end if;
  select * into p from public.properties where id = pid;
  select * into me from public.profiles where id = auth.uid();
  select public.short_name(pr.name) into landlord from public.profiles pr where pr.id = p.owner_id;
  select coalesce(jsonb_agg(jsonb_build_object('month', y.month, 'amount', y.amount, 'paid_on', y.paid_on,
           'on_time', y.paid_on is not null and y.paid_on <= public.due_in(y.month, p.due_day))
           order by y.month), '[]'::jsonb),
         count(*), count(*) filter (where y.paid_on is not null and y.paid_on <= public.due_in(y.month, p.due_day)),
         coalesce(sum(y.amount), 0)
    into rows, n, ontime, total
    from public.payments y
   where y.property_id = pid and y.kind = 'kira' and y.status = 'approved' and y.month between from_month and to_month;
  d := jsonb_build_object('tenant', me.name, 'property', p.name, 'addr', p.addr, 'landlord', landlord,
         'from', from_month, 'to', to_month, 'rows', rows, 'months', n, 'on_time', ontime, 'total', total, 'issued_at', now());
  c := upper(substr(md5(gen_random_uuid()::text), 1, 10));
  insert into public.rent_certificates (code, property_id, tenant_id, from_month, to_month, data) values (c, pid, auth.uid(), from_month, to_month, d);
  return jsonb_build_object('code', c, 'data', d);
end $$;
grant execute on function public.create_rent_certificate(text, text, text) to authenticated;

create or replace function public.karne_data(tid uuid, uid uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t public.tenancies; p public.properties; me public.profiles; landlord text; prev date; fm text; um text;
        rows jsonb; n int; ontime int; late int; avgd numeric; total numeric; taken numeric; refunded numeric; refunded_on text; deducted numeric; st text;
begin
  select * into t from public.tenancies where id = tid;
  select * into p from public.properties where id = t.property_id;
  select * into me from public.profiles where id = uid;
  select public.short_name(pr.name) into landlord from public.profiles pr where pr.id = p.owner_id;
  select max(c.ended_on) into prev from public.tenancies c where c.property_id = t.property_id and c.status = 'closed' and c.ended_on < t.started_on;
  fm := greatest(to_char(t.started_on, 'YYYY-MM'), coalesce(to_char(prev + 1, 'YYYY-MM'), ''));
  um := to_char(coalesce(t.ended_on, (now() at time zone 'Europe/Istanbul')::date), 'YYYY-MM');
  with y as (
    select x.month, x.amount, x.paid_on, x.paid_on - public.due_in(x.month, p.due_day) as delay
      from public.payments x
     where x.property_id = t.property_id and x.kind = 'kira' and x.status = 'approved' and x.month between fm and um
  )
  select coalesce(jsonb_agg(jsonb_build_object('month', y.month, 'amount', y.amount, 'paid_on', y.paid_on,
           'on_time', y.paid_on is not null and y.delay <= 0, 'delay', greatest(coalesce(y.delay, 0), 0)) order by y.month), '[]'::jsonb),
         count(*), count(*) filter (where y.paid_on is not null and y.delay <= 0), count(*) filter (where y.delay > 0),
         round(avg(y.delay) filter (where y.delay > 0), 1), coalesce(sum(y.amount), 0)
    into rows, n, ontime, late, avgd, total
    from y;
  taken := nullif(coalesce(t.deposit_start, 0), 0);
  if jsonb_typeof(t.move_out -> 'refunded') = 'object' then
    refunded := (t.move_out -> 'refunded' ->> 'amount')::numeric;
    refunded_on := t.move_out -> 'refunded' ->> 'date';
  end if;
  select coalesce(sum((d ->> 'amount')::numeric), 0) into deducted
    from jsonb_array_elements(case when jsonb_typeof(t.move_out -> 'deductions') = 'array' then t.move_out -> 'deductions' else '[]'::jsonb end) d;
  st := case when taken is null then 'yok' when refunded is null then 'kayit_yok' when deducted > 0 then 'kesinti' else 'iade' end;
  return jsonb_build_object('type', 'karne', 'tenant', me.name, 'property', p.name, 'addr', p.addr, 'landlord', landlord,
    'started_on', t.started_on, 'ended_on', t.ended_on, 'from', fm, 'to', um,
    'rows', rows, 'months', n, 'on_time', ontime, 'on_time_rate', case when n > 0 then round(100.0 * ontime / n) end,
    'late', late, 'avg_delay', avgd, 'total', total,
    'deposit', jsonb_build_object('status', st, 'taken', taken, 'refunded', refunded, 'refunded_on', refunded_on, 'deducted', deducted),
    'issued_at', now());
end $$;
revoke execute on function public.karne_data(uuid, uuid) from public, anon, authenticated;

-- ===== migration: 20261212202221_tahakkuk_kist_hatirlatma.sql =====
-- Otomatik tahakkuk önceki ayın 25'inde, ay ortası sözleşmede kıst kira, tek hatırlatma düzeni, sözleşme geçmişinde ortak gider günü.
--
-- 1. site_auto_run: ayın kira ve aidatı bir önceki ayın 25'inde yazılır (Mart kaydı 25 Şubat'ta). Böylece vade ayın 1–3'ü olsa da
--    "son ödemeden 3 gün önce" hatırlatması gider (kayıt artık hatırlatmadan önce vardır). 25'i kaçırılırsa (iş çalışmadıysa ya da ayar
--    sonradan açıldıysa) ayın içinde yine yazılır. run_day artık kullanılmaz (sütun eski istemci için kalır).
-- 2. AVM, depo, GYO: sözleşme ay ortasında başlar ya da biterse o ayın kirası ve ortak gideri gün oranında yazılır (20 Mart başlangıç →
--    Mart için 12/31). Vade sözleşme başlangıcından önceye düşmez. Yönetim yazılan tutarı elle değiştirebilir (guard_site_charges izin verir).
-- 3. daily_reminders (mülk sahibi tarafı): gecikme hatırlatması haftada bir yerine vadeden 5 ve 15 gün sonra; site ve AVM ile aynı düzen
--    (3 gün önce, son gün, 5 ve 15 gün sonra).
-- 4. site_unit_leases.aidat_due_day: ticari çıkışta birimin ortak gider günü de sözleşme geçmişine yazılır. Çıkışta gelecek ayın önceden
--    yazılmış, ödenmemiş otomatik kira ve ortak gideri silinir (25'i ile ayın sonu arasında ayrılan kiracı).
-- Yalnız sütun ekler ve işlevleri yeniler: eski kodla uyumlu, yeniden çalıştırılabilir.

alter table public.site_unit_leases add column if not exists aidat_due_day int;

/** Otomatik tahakkuk: hedef ay, bugün 25'i ya da sonrasıysa gelecek ay, değilse bu ay. Sitede aidatı tanımlı her daire; AVM, depo ve GYO'da
    kiracısı olan ve sözleşmesi o ay süren birimlerin kirası ve ortak gideri (ay ortası başlangıç ya da bitişte gün oranında). Vade: kira için
    birimin günü, yoksa kurumun kira günü; ortak gider için birimin ortak gider günü, yoksa kurumun ortak gider günü, yoksa kira günü; sözleşme
    başlangıcından önceye düşmez. Aynı ay için ikinci çalıştırma bir şey eklemez. */
create or replace function public.site_auto_run(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare a record;
        m0 date := case when extract(day from today) >= 25 then (date_trunc('month', today) + interval '1 month')::date else date_trunc('month', today)::date end;
        m text := to_char(m0, 'YYYY-MM');
        m1 date := (m0 + interval '1 month' - interval '1 day')::date;
        dm int := extract(day from (m0 + interval '1 month' - interval '1 day'))::int;
        n int := 0; k int; missing boolean;
begin
  for a in select s.*, o.sector, o.modules from public.site_auto s join public.organizations o on o.id = s.org_id and o.status = 'active'
           where s.enabled and o.sector in ('site','avm','depo','gyo')
             and coalesce(s.last_month, '') < m and m >= coalesce(s.start_month, m) loop
    missing := false;
    if a.sector = 'site' then
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on)
      select a.org_id, u.id, m, 'aidat', '', u.aidat, public.due_in(m, a.due_day)
      from public.site_units u where u.org_id = a.org_id and u.aidat > 0
      on conflict (unit_id, month, kind, title) do nothing;
      get diagnostics k = row_count;
      n := n + k;
    else
      -- Kiracısı olan ve sözleşmesi bu ay süren birimler; part: ayın sözleşmeli gün oranı (tam ay 1).
      create temporary table if not exists _auto_units (id uuid, rent numeric, currency text, rate numeric, mult numeric, aidat numeric, due date) on commit drop;
      alter table _auto_units add column if not exists aidat_due date;
      alter table _auto_units add column if not exists part numeric;
      truncate _auto_units;
      insert into _auto_units (id, rent, currency, rate, mult, aidat, due, aidat_due, part)
      select x.id, x.rent, x.currency, x.rate, x.mult, x.aidat,
             case when x.rd is not null then greatest(public.due_in(m, x.rd), x.starts) end,
             case when x.ad is not null then greatest(public.due_in(m, x.ad), x.starts) end,
             ((least(m1, coalesce(x.lease_end, m1)) - greatest(m0, coalesce(x.lease_start, m0)) + 1)::numeric / dm)
      from (select u.id, u.rent, u.currency, public.fx_rate(u.currency, today) as rate,
                   case when u.vat then 1.2 when u.stopaj then 0.8 else 1 end as mult, u.aidat, u.lease_start, u.lease_end,
                   coalesce(u.due_day, a.rent_due_day) as rd,
                   coalesce(u.aidat_due_day, case when a.rent_due_day is not null then a.due_day end) as ad,
                   greatest(m0, coalesce(u.lease_start, m0)) as starts
              from public.site_units u
             where u.org_id = a.org_id
               and (u.lease_start is null or u.lease_start <= m1) and (u.lease_end is null or u.lease_end >= m0)
               and (exists (select 1 from public.site_residents r where r.unit_id = u.id and r.role = 'kiraci')
                    or exists (select 1 from public.properties p join public.memberships mb on mb.property_id = p.id and mb.role = 'tenant' where p.site_unit_id = u.id))) x;
      insert into public.site_charges (org_id, unit_id, month, kind, title, amount, currency, fx, orig_amount, due_on)
      select a.org_id, x.id, m, 'kira', '', round(x.rent * x.part * x.rate * x.mult, 2), x.currency,
             case when x.currency <> 'TRY' then x.rate end,
             case when x.currency <> 'TRY' then (case when x.part = 1 then x.rent else round(x.rent * x.part, 2) end) end, x.due
      from _auto_units x where x.rent > 0 and x.rate is not null
      on conflict (unit_id, month, kind, title) do nothing;
      get diagnostics k = row_count;
      n := n + k;
      if 'ortak_gider' = any(a.modules) then
        insert into public.site_charges (org_id, unit_id, month, kind, title, amount, due_on)
        select a.org_id, x.id, m, 'ortak_gider', '', case when x.part = 1 then x.aidat else round(x.aidat * x.part, 2) end, coalesce(x.aidat_due, x.due) from _auto_units x where x.aidat > 0
        on conflict (unit_id, month, kind, title) do nothing;
        get diagnostics k = row_count;
        n := n + k;
      end if;
      missing := exists (select 1 from _auto_units x where x.rent > 0 and x.rate is null);
    end if;
    -- Kuru henüz olmayan dövizli birim varsa ay kapanmaz; iş ertesi gün yalnız eksikleri yazar.
    if not missing then update public.site_auto set last_month = m where org_id = a.org_id; end if;
  end loop;
  return n;
end $$;
revoke execute on function public.site_auto_run(date) from public, anon, authenticated;

-- Aşağıdaki iki işlev önceki tanımlarının aynısıdır; daily_reminders'ta yalnız gecikme günleri (5 ve 15) değişti. site_tenant_moveout'ta
-- aidat_due_day sütunu yazılır ve birimin son kiracısı ayrılırken gelecek ayların önceden yazılmış, ödenmemiş otomatik kaydı silinir.

create or replace function public.daily_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare
  p      public.properties;
  mb     public.memberships;
  s      jsonb;
  mkey   text := to_char(today, 'YYYY-MM');
  due    date;
  paid   text;
  soon   date;   -- yaklaşan vade: bu ayın vadesi geçtiyse gelecek ayınki (ayın 1'i vadeli kira için ay sonunda hatırlatma)
  spaid  text;
  lkey   text;   -- gecikmesi bakılan ay: bu ayın vadesi henüz gelmediyse geçen ay (ay sonu vadeli kiranın gecikmesi ertesi ay görünür)
  ldue   date;
  lpaid  text;
  n      int := 0;
  before int;
begin
  select count(*) into before from public.notifications;

  for p in select * from public.properties loop
    continue when p.start_date > today;                      -- sözleşme henüz başlamadı
    due := public.due_in(to_char(today, 'YYYY-MM'), p.due_day);
    -- İlk ayda vade, sözleşme başlangıcından önceye düşmez (yeni eklenen mülk için "kira gecikti" gitmez).
    if to_char(p.start_date, 'YYYY-MM') = mkey and p.start_date > due then due := p.start_date; end if;
    select status into paid from public.payments where property_id = p.id and month = mkey and kind = 'kira';
    if today > due then lkey := mkey; ldue := due; lpaid := paid;
    else
      lkey := to_char(today - interval '1 month', 'YYYY-MM');
      ldue := public.due_in(lkey, p.due_day);
      if to_char(p.start_date, 'YYYY-MM') = lkey and p.start_date > ldue then ldue := p.start_date; end if;
      if to_char(p.start_date, 'YYYY-MM') > lkey then ldue := null; end if;   -- geçen ay sözleşme yoktu
      select status into lpaid from public.payments where property_id = p.id and month = lkey and kind = 'kira';
    end if;
    soon := case when due >= today then due
                 else public.due_in(to_char(today + interval '1 month', 'YYYY-MM'), p.due_day) end;
    select status into spaid from public.payments where property_id = p.id and month = to_char(soon, 'YYYY-MM') and kind = 'kira';

    for mb in select * from public.memberships where property_id = p.id loop
      select settings into s from public.profiles where id = mb.user_id;

      -- Ayarlardan kapatılan hatırlatma türleri atlanır (varsayılan açık).
      -- Kira günü yaklaşıyor: kiracıya ve mülk sahibine (ödeme henüz yoksa).
      if spaid is null and coalesce((s ->> 'remindRent')::boolean, true)
         and soon - today = coalesce((s ->> 'rentDays')::int, 3) and soon <= p.contract_end then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id,
                case when mb.role = 'tenant' then 'Kira günü yaklaşıyor' else p.name || ': kira günü yaklaşıyor' end,
                case when mb.role = 'tenant'
                     then p.name || ': ' || public.fmt_tl(p.rent) || ', son gün ' || to_char(soon, 'DD.MM.YYYY') || '.'
                     else public.fmt_tl(p.rent) || ' kira ' || to_char(soon, 'DD.MM.YYYY') || ' tarihinde ödenecek; henüz dekont yok.' end,
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'rent-soon-' || p.id)
        on conflict do nothing;
      end if;

      -- Kira günü (kiracı; ödeme henüz yoksa)
      if mb.role = 'tenant' and paid is null and due = today and coalesce((s ->> 'remindRent')::boolean, true) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, 'Bugün kira günü', p.name || ': ' || public.fmt_tl(p.rent) || '. Ödeyince dekontu yükle.',
                '#/kiraci/odemeler', 'rent-due-' || p.id)
        on conflict do nothing;
      end if;

      -- Kira gecikti: vadeden 5 ve 15 gün sonra, iki tarafa (site ve AVM hatırlatmalarıyla aynı düzen)
      if ldue is not null and (lpaid is null or lpaid = 'rejected') and today - ldue in (5, 15)
         and coalesce((s ->> 'lateNotice')::boolean, true) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id,
                case when mb.role = 'tenant' then 'Kira gecikti' else p.name || ': kira gecikti' end,
                to_char(ldue, 'DD.MM.YYYY') || ' vadeli kira ' || (today - ldue) || ' gündür ödenmedi.',
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'rent-late-' || p.id)
        on conflict do nothing;
      end if;

      -- Sözleşme yenileme
      if coalesce((s ->> 'remindRenew')::boolean, true)
         and p.contract_end - today in (coalesce((s ->> 'renewDays')::int, 60), 30, 7) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, p.name || ': sözleşme yenileme',
                'Sözleşme ' || to_char(p.contract_end, 'DD.MM.YYYY') || ' tarihinde yenileniyor (' || (p.contract_end - today) || ' gün).',
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'renew-' || p.id)
        on conflict do nothing;
      end if;

      -- DASK (ev sahibi)
      if mb.role = 'landlord' and p.dask is not null and coalesce((s ->> 'remindIns')::boolean, true)
         and p.dask - today in (coalesce((s ->> 'insDays')::int, 30), 7) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, p.name || ': DASK yenileme',
                'Poliçe ' || to_char(p.dask, 'DD.MM.YYYY') || ' tarihinde bitiyor.',
                '#/mulk-sahibi/mulk/' || p.id || '/belge', 'dask-' || p.id)
        on conflict do nothing;
      end if;
    end loop;
  end loop;

  -- Tahliye taahhütnamesi tarihleri
  insert into public.notifications (user_id, property_id, title, body, url, tag)
  select m.user_id, d.property_id, 'Tahliye tarihi yaklaşıyor',
         'Taahhütnamedeki tarih: ' || to_char(d.until, 'DD.MM.YYYY'),
         case when m.role = 'tenant' then '#/kiraci/belgeler' else '#/mulk-sahibi/mulk/' || d.property_id || '/belge' end,
         'evict-' || d.id
  from public.documents d
  join public.memberships m on m.property_id = d.property_id
  left join public.profiles pr on pr.id = m.user_id
  where d.cat = 'Tahliye taahhütnamesi' and d.until is not null
    and coalesce((pr.settings ->> 'remindEvict')::boolean, true)
    and d.until - today in (coalesce((pr.settings ->> 'evictDays')::int, 90), 30, 7)
  on conflict do nothing;

  select count(*) - before into n from public.notifications;
  return n;
end $$;
revoke execute on function public.daily_reminders(date) from public, anon, authenticated;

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
  if not exists (select 1 from public.site_residents o where o.unit_id = u.id and o.role = 'kiraci' and o.id <> rid) then
    delete from public.site_charges c
     where c.unit_id = u.id and c.kind in ('kira', 'ortak_gider') and c.status = 'open' and coalesce(c.paid_amount, 0) = 0 and c.receipt_path is null
       and c.month > to_char((now() at time zone 'Europe/Istanbul')::date, 'YYYY-MM');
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

-- ===== migration: 20261212220058_tahakkuk_uzlasma.sql =====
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

-- ===== migration: 20261212225245_hatirlatma_donem.sql =====
-- Hatırlatmalarda dönem kuralı ve alıcı, boş mülk, kira artışı zamanı (denetim bulguları 1, 2, 3, 5, 7, 8).
--
-- 1. site_reminders ve site_malik_late: alıcı, tahakkuku uygulamada görebilen kişi olmalı (dönem kuralı: site_charge_ok, carried,
--    site_owed_ok). Önceki sakinin borcu yeni sakine bildirilmez; ayrılırken borcu üzerinde kalan eski sakine (owed_by_period) hatırlatma
--    kendi arşiv bağlantısıyla gider. Kural kopyalanmaz: site_charge_visible_to aynı işlevleri alıcının kimliğiyle değerlendirir.
-- 8. Kira, ortak gider ve ciro farkı kiracıya; aidat, yakıt, demirbaş ve özel toplama dairenin ödeyen rolüne (site_payer) gider
--    (site_leave_debts ile aynı). Başlık türü yazar (kira / ortak gider / ciro farkı / aidat / ödeme).
-- 2. daily_reminders: kiracılığı kapatılmış ve yenisi açılmamış mülkte hatırlatma gitmez; yeni kiracılıkta önceki dönemin gecikmesi sorulmaz.
-- 5. daily_reminders: süresi geçen konut sözleşmesi yıllık uzar (istemcideki normalize gibi); kira tutarı artış tarihine göre (rent_history).
-- 7. daily_reminders: kısmen ödenmiş kiranın kalanı için de 5 ve 15 gün sonra gecikme hatırlatması.
-- 3. AVM, depo, GYO: ayın kirası vade günündeki kiradır (site_rent_changes); birimin kirası değişince (kira artışı) yazılmış, ödenmemiş ve
--    elle değiştirilmemiş otomatik kira kayıtlarından vadesi henüz gelmemiş olanlar yeni kirayla güncellenir (ayrılan sakine bırakılan ya da
--    devredilen borca, vadesi geçmiş aya dokunulmaz).
-- Yalnız işlevleri ve bir tetikleyiciyi yeniler: eski istemciyle uyumlu, yeniden çalıştırılabilir.

/** Mülkün belirli bir gündeki kirası: o güne kadar geçerli olan son kira geçmişi kaydı; geçmiş yoksa mülkteki kira (istemcideki rentAt). */
create or replace function public.property_rent_at(pid text, d date, fallback numeric)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(
    (select h.amount from public.rent_history h where h.property_id = pid and h.from_date <= d order by h.from_date desc limit 1),
    (select h.amount from public.rent_history h where h.property_id = pid order by h.from_date limit 1),
    fallback)
$$;
revoke execute on function public.property_rent_at(text, date, numeric) from public, anon, authenticated;

/** İç işlev: kişi bu tahakkuku uygulamada görebilir mi (sc_read politikasının sakin kuralı, kişinin kimliğiyle). Zamanlanmış işler içindir. */
create or replace function public.site_charge_visible_to(cid uuid, uid uuid)
returns boolean language plpgsql volatile security definer set search_path = public as $$
declare prev text := current_setting('request.jwt.claim.sub', true); ok boolean;
begin
  if uid is null then return false; end if;
  perform set_config('request.jwt.claim.sub', uid::text, true);
  select public.site_role(c.unit_id) is not null
         and (c.carried or public.site_charge_ok(c.unit_id, c.month, c.created_at, c.status, c.paid_by))
         and public.site_owed_ok(c.unit_id, c.owed_by_period)
    into ok from public.site_charges c where c.id = cid;
  perform set_config('request.jwt.claim.sub', coalesce(prev, ''), true);
  return coalesce(ok, false);
end $$;
revoke execute on function public.site_charge_visible_to(uuid, uuid) from public, anon, authenticated;

/** Site, AVM, depo ve GYO hatırlatmaları: son ödemeden 3 gün önce, son gün, 5 ve 15 gün sonra. Alıcı: türün ödeyeni olan ve kaydı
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
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_reminders(date) from public, anon, authenticated;

/** Konut sitesi: aidatı kiracının ödediği dairede malike gecikme bildirimi (5–40 gün). Yalnız malikin uygulamada görebildiği kayıt
    (önceki malikin dönemindeki borç daireyi yeni alana bildirilmez). */
create or replace function public.site_malik_late(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare before int;
begin
  select count(*) into before from public.notifications;
  insert into public.notifications (user_id, title, body, url, tag)
  select distinct on (r.user_id, c.id) r.user_id,
         public.unit_label(c.unit_id) || ': kiracı aidatı ödemedi',
         o.name || ' · ' || to_char(to_date(c.month, 'YYYY-MM'), 'MM.YYYY') || ' ' || public.charge_word(c.kind, c.title) || ' '
           || public.fmt_tl(c.amount - case when c.status = 'partial' then c.paid_amount else 0 end)
           || ' henüz ödenmedi; son gün ' || to_char(c.last_day, 'DD.MM.YYYY') || ' idi.',
         '/uygulama/sitem', 'aidat-malik-late-' || c.id
  from (select x.*, coalesce(x.due_on, (date_trunc('month', to_date(x.month, 'YYYY-MM')) + interval '1 month' - interval '1 day')::date) as last_day
          from public.site_charges x where x.status in ('open','partial','rejected')) c
  join public.organizations o on o.id = c.org_id and o.status = 'active' and o.sector = 'site'
  join public.site_residents r on r.unit_id = c.unit_id and r.role = 'malik' and r.user_id is not null
  left join public.profiles pr on pr.id = r.user_id
  where today - c.last_day between 5 and 40
    and public.site_payer(c.unit_id) = 'kiraci'
    and coalesce((pr.settings ->> 'malikAidat')::boolean, true)
    and not exists (select 1 from public.notifications n where n.user_id = r.user_id and n.tag = 'aidat-malik-late-' || c.id)
    and public.site_charge_visible_to(c.id, r.user_id)
  on conflict do nothing;
  return (select count(*) from public.notifications) - before;
end $$;
revoke execute on function public.site_malik_late(date) from public, anon, authenticated;


-- Mülk sahibi tarafı: önceki tanımın (tahakkuk_kist_hatirlatma) aynısı; boş mülk, açık kiracılık sınırı, yıllık uzayan sözleşme,
-- artış tarihine göre kira ve kısmi ödeme değişti.
create or replace function public.daily_reminders(today date default (now() at time zone 'Europe/Istanbul')::date)
returns int language plpgsql security definer set search_path = public as $$
declare
  p      public.properties;
  mb     public.memberships;
  s      jsonb;
  mkey   text := to_char(today, 'YYYY-MM');
  due    date;
  paid   text;
  soon   date;   -- yaklaşan vade: bu ayın vadesi geçtiyse gelecek ayınki (ayın 1'i vadeli kira için ay sonunda hatırlatma)
  spaid  text;
  lkey   text;   -- gecikmesi bakılan ay: bu ayın vadesi henüz gelmediyse geçen ay (ay sonu vadeli kiranın gecikmesi ertesi ay görünür)
  ldue   date;
  lpaid  text;
  ce     date;   -- sözleşme bitişi: süresi geçen konut sözleşmesi yıllık uzar (istemcideki normalize ile aynı)
  rent   numeric;
  topen  date;   -- açık kiracılığın başlangıcı
  vacant boolean; -- kiracılığı kapatılmış, yenisi açılmamış: kira ve sözleşme hatırlatması yok (DASK sürer)
  n      int := 0;
  before int;
begin
  select count(*) into before from public.notifications;

  for p in select * from public.properties loop
    continue when p.start_date > today;                      -- sözleşme henüz başlamadı
    -- Kiracılığı kapatılmış ve yenisi açılmamış (boş) mülk: kira beklenmez, hatırlatma ve gecikme gitmez.
    select t.started_on into topen from public.tenancies t where t.property_id = p.id and t.status = 'open';
    vacant := topen is null and exists (select 1 from public.tenancies t where t.property_id = p.id and t.status = 'closed');
    ce := p.contract_end;
    while ce is not null and ce < today loop   -- 29 Şubat istemcideki gibi ertesi yıl 1 Mart olur
      ce := case when to_char(ce, 'MM-DD') = '02-29' then (ce + interval '1 year' + interval '1 day')::date else (ce + interval '1 year')::date end;
    end loop;
    due := public.due_in(to_char(today, 'YYYY-MM'), p.due_day);
    -- İlk ayda vade, sözleşme başlangıcından önceye düşmez (yeni eklenen mülk için "kira gecikti" gitmez).
    if to_char(p.start_date, 'YYYY-MM') = mkey and p.start_date > due then due := p.start_date; end if;
    select status into paid from public.payments where property_id = p.id and month = mkey and kind = 'kira';
    if today > due then lkey := mkey; ldue := due; lpaid := paid;
    else
      lkey := to_char(today - interval '1 month', 'YYYY-MM');
      ldue := public.due_in(lkey, p.due_day);
      if to_char(p.start_date, 'YYYY-MM') = lkey and p.start_date > ldue then ldue := p.start_date; end if;
      if to_char(p.start_date, 'YYYY-MM') > lkey then ldue := null; end if;   -- geçen ay sözleşme yoktu
      select status into lpaid from public.payments where property_id = p.id and month = lkey and kind = 'kira';
    end if;
    -- Gecikmesi bakılan vade açık kiracılıktan önceyse (yeni kiracı) önceki dönemin kirası sorulmaz.
    if topen is not null and ldue < topen then ldue := null; end if;
    soon := case when due >= today then due
                 else public.due_in(to_char(today + interval '1 month', 'YYYY-MM'), p.due_day) end;
    select status into spaid from public.payments where property_id = p.id and month = to_char(soon, 'YYYY-MM') and kind = 'kira';
    rent := public.property_rent_at(p.id, soon, p.rent);   -- yaklaşan vadedeki kira (artış tarihinden sonra yeni kira)

    for mb in select * from public.memberships where property_id = p.id loop
      select settings into s from public.profiles where id = mb.user_id;

      -- Ayarlardan kapatılan hatırlatma türleri atlanır (varsayılan açık).
      -- Kira günü yaklaşıyor: kiracıya ve mülk sahibine (ödeme henüz yoksa).
      if not vacant and spaid is null and coalesce((s ->> 'remindRent')::boolean, true)
         and soon - today = coalesce((s ->> 'rentDays')::int, 3) and soon <= ce then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id,
                case when mb.role = 'tenant' then 'Kira günü yaklaşıyor' else p.name || ': kira günü yaklaşıyor' end,
                case when mb.role = 'tenant'
                     then p.name || ': ' || public.fmt_tl(rent) || ', son gün ' || to_char(soon, 'DD.MM.YYYY') || '.'
                     else public.fmt_tl(rent) || ' kira ' || to_char(soon, 'DD.MM.YYYY') || ' tarihinde ödenecek; henüz dekont yok.' end,
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'rent-soon-' || p.id)
        on conflict do nothing;
      end if;

      -- Kira günü (kiracı; ödeme henüz yoksa)
      if not vacant and mb.role = 'tenant' and paid is null and due = today and coalesce((s ->> 'remindRent')::boolean, true) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, 'Bugün kira günü', p.name || ': ' || public.fmt_tl(rent) || '. Ödeyince dekontu yükle.',
                '#/kiraci/odemeler', 'rent-due-' || p.id)
        on conflict do nothing;
      end if;

      -- Kira gecikti: vadeden 5 ve 15 gün sonra, iki tarafa (site ve AVM hatırlatmalarıyla aynı düzen)
      if not vacant and ldue is not null and (lpaid is null or lpaid in ('rejected', 'partial')) and today - ldue in (5, 15)
         and coalesce((s ->> 'lateNotice')::boolean, true) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id,
                case when mb.role = 'tenant' then 'Kira gecikti' else p.name || ': kira gecikti' end,
                to_char(ldue, 'DD.MM.YYYY') || case when lpaid = 'partial' then ' vadeli kiranın kalanı ' else ' vadeli kira ' end || (today - ldue) || ' gündür ödenmedi.',
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'rent-late-' || p.id)
        on conflict do nothing;
      end if;

      -- Sözleşme yenileme
      if not vacant and coalesce((s ->> 'remindRenew')::boolean, true)
         and ce - today in (coalesce((s ->> 'renewDays')::int, 60), 30, 7) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, p.name || ': sözleşme yenileme',
                'Sözleşme ' || to_char(ce, 'DD.MM.YYYY') || ' tarihinde yenileniyor (' || (ce - today) || ' gün).',
                case when mb.role = 'tenant' then '#/kiraci/odemeler' else '#/mulk-sahibi/mulk/' || p.id || '/odeme' end,
                'renew-' || p.id)
        on conflict do nothing;
      end if;

      -- DASK (ev sahibi)
      if mb.role = 'landlord' and p.dask is not null and coalesce((s ->> 'remindIns')::boolean, true)
         and p.dask - today in (coalesce((s ->> 'insDays')::int, 30), 7) then
        insert into public.notifications (user_id, property_id, title, body, url, tag)
        values (mb.user_id, p.id, p.name || ': DASK yenileme',
                'Poliçe ' || to_char(p.dask, 'DD.MM.YYYY') || ' tarihinde bitiyor.',
                '#/mulk-sahibi/mulk/' || p.id || '/belge', 'dask-' || p.id)
        on conflict do nothing;
      end if;
    end loop;
  end loop;

  -- Tahliye taahhütnamesi tarihleri
  insert into public.notifications (user_id, property_id, title, body, url, tag)
  select m.user_id, d.property_id, 'Tahliye tarihi yaklaşıyor',
         'Taahhütnamedeki tarih: ' || to_char(d.until, 'DD.MM.YYYY'),
         case when m.role = 'tenant' then '#/kiraci/belgeler' else '#/mulk-sahibi/mulk/' || d.property_id || '/belge' end,
         'evict-' || d.id
  from public.documents d
  join public.memberships m on m.property_id = d.property_id
  left join public.profiles pr on pr.id = m.user_id
  where d.cat = 'Tahliye taahhütnamesi' and d.until is not null
    and coalesce((pr.settings ->> 'remindEvict')::boolean, true)
    and d.until - today in (coalesce((pr.settings ->> 'evictDays')::int, 90), 30, 7)
  on conflict do nothing;

  select count(*) - before into n from public.notifications;
  return n;
end $$;
revoke execute on function public.daily_reminders(date) from public, anon, authenticated;

-- Otomatik tahakkuk: önceki tanımın (tahakkuk_uzlasma) aynısı; kira, vade günündeki kiradır.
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
      -- Kira: vade günündeki kira (artış tarihinden önceki aylar eski kiradan; mülk sahibi tarafındaki rentAt ile aynı kural).
      cross join lateral (values ('kira', public.site_unit_rent_at(x.id, coalesce(x.due, m0))), ('ortak_gider', x.aidat)) as y(kind, amt)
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

/** İç işlev: birimin kirası değişince (old_rent → birimdeki kira) işin yazdığı, vadesi henüz gelmemiş, ödenmemiş, dekontsuz, elle
    değiştirilmemiş, ayrılan sakine bırakılmamış ve devredilmemiş kira kayıtları vade günündeki kirayla yeniden hesaplanır. Gün oranı
    kaydın kendisinden (yazılan tutar / eski kira), kur ve KDV/stopaj çarpanı kayıttan alınır; döviz cinsi değiştiyse kayda dokunulmaz
    (site_auto_run uzlaştırır). Vadesi geçmiş aylar ve borçlar eski kirada kalır. */
create or replace function public.site_auto_rent_refresh(unit uuid, old_rent numeric)
returns int language plpgsql security definer set search_path = public as $$
declare u public.site_units; w record; v_rent numeric; v_part numeric; v_base numeric; v_rate numeric; v_amt numeric; n int := 0;
        today date := (now() at time zone 'Europe/Istanbul')::date;
begin
  select * into u from public.site_units where id = unit;
  if u.id is null or not (old_rent > 0) then return 0; end if;
  for w in select aw.*, c.id as cid, c.fx as cfx from public.site_auto_written aw
             join public.site_charges c on c.unit_id = aw.unit_id and c.month = aw.month and c.kind = aw.kind and c.title = ''
            where aw.unit_id = unit and aw.kind = 'kira' and aw.amount is not null
              and c.status = 'open' and coalesce(c.paid_amount, 0) = 0 and c.receipt_path is null
              and c.owed_by_period is null and not c.carried
              and c.amount = aw.amount and c.due_on is not distinct from aw.due
              and coalesce(aw.due, (to_date(aw.month, 'YYYY-MM') + interval '1 month' - interval '1 day')::date) >= today
              and aw.currency is not distinct from u.currency loop
    v_rent := public.site_unit_rent_at(unit, coalesce(w.due, to_date(w.month, 'YYYY-MM')));
    continue when not (v_rent > 0);
    v_part := w.base / old_rent;
    continue when v_part <= 0 or v_part > 1;                 -- kayıt eski kiradan yazılmamış: dokunulmaz
    v_base := case when w.base = old_rent then v_rent else round(v_rent * v_part, 2) end;
    continue when v_base = w.base;
    v_rate := case when w.currency <> 'TRY' then coalesce(w.cfx, public.fx_rate(w.currency, today)) else 1 end;
    continue when v_rate is null;
    v_amt := round(v_base * v_rate * w.mult, 2);
    update public.site_charges set amount = v_amt, orig_amount = case when w.currency <> 'TRY' then v_base end where id = w.cid;
    update public.site_auto_written set base = v_base, amount = v_amt where unit_id = unit and month = w.month and kind = 'kira';
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.site_auto_rent_refresh(uuid, numeric) from public, anon, authenticated;

/** Birimin kirası değişince (kira artışı ya da düzeltme) otomatik kira kayıtları güncellenir. Tahakkuk yetkisi olmayan yönetici için
    kayıtlara dokunulmaz (guard_site_charges zaten izin vermezdi). */
create or replace function public.site_unit_rent_sync()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.rent is distinct from old.rent and (auth.uid() is null or public.is_admin() or public.org_can(new.org_id, 'charges.manage')) then
    perform public.site_auto_rent_refresh(new.id, old.rent);
  end if;
  return null;
end $$;
revoke execute on function public.site_unit_rent_sync() from public, anon, authenticated;
drop trigger if exists site_unit_rent_sync on public.site_units;
create trigger site_unit_rent_sync after update of rent on public.site_units for each row execute function public.site_unit_rent_sync();

-- ===== migration: 20261212232455_ticari_cikis_kur.sql =====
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

-- ===== migration: 20261213194527_crm_sablonlar.sql =====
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

-- ===== migration: 20261215193013_whatsapp_crm.sql =====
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
