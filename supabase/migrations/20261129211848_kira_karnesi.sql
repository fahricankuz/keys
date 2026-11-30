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
