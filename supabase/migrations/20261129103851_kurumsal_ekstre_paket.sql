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
