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
