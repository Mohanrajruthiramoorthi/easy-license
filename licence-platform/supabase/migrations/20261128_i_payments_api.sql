-- Migration I: payments API (Phase 2).
-- Other apps take the money (Razorpay, UPI, ...) and call us with the provider's payment id. We record it, trust it,
-- and apply the paid period to the business's licence. Append-only ledger; wrong payments are fixed by a reversal row.

-- 1. API clients: one key per calling app. Only a SHA-256 hash of the key is stored.
create table public.api_clients (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(btrim(name)) between 2 and 80),
  key_prefix text not null,
  key_hash text not null unique,
  status text not null default 'active' check (status in ('active','inactive')),
  created_at timestamptz not null default now(),
  created_by uuid references public.users(id),
  deleted_at timestamptz, deleted_by uuid, delete_reason text,
  constraint api_clients_delete_reason_chk check (deleted_at is null or char_length(btrim(coalesce(delete_reason, ''))) >= 3)
);
alter table public.api_clients enable row level security;
revoke all on public.api_clients from anon, authenticated;
grant select (id, name, key_prefix, status, created_at, created_by) on public.api_clients to authenticated;
create policy api_clients_read on public.api_clients for select to authenticated using ((select private.my_role()) = 'super_admin');
create trigger api_clients_audit after insert or update or delete on public.api_clients for each row execute function private.audit_row();
create trigger api_clients_no_delete before delete on public.api_clients for each row execute function private.block_hard_delete();
create trigger api_clients_no_truncate before truncate on public.api_clients for each statement execute function private.block_log_change();

create or replace function private.masked_columns(t text) returns text[] language sql immutable set search_path = '' as $$
  select case t
    when 'users' then array['name','email','phone']
    when 'invites' then array['name','email','phone']
    when 'businesses' then array['phone','email','address_line']
    when 'api_clients' then array['key_hash']
    else array[]::text[] end $$;

-- 2. Payment ledger columns
alter table public.payments
  add column kind text not null default 'payment' check (kind in ('payment','reversal')),
  add column client_id uuid references public.api_clients(id),
  add column provider text,
  add column external_id text,
  add column method text,
  add column currency text not null default 'INR',
  add column period_months int check (period_months between 1 and 120),
  add column licence_id uuid references public.licences(id),
  add column reversal_of uuid references public.payments(id),
  add column note text,
  add constraint payments_payment_ref_chk check (kind <> 'payment' or (provider is not null and external_id is not null)),
  add constraint payments_reversal_ref_chk check (kind <> 'reversal' or reversal_of is not null);
create unique index payments_provider_external_key on public.payments (provider, external_id) where kind = 'payment';
create unique index payments_one_reversal_key on public.payments (reversal_of) where kind = 'reversal';
create index payments_licence_id_idx on public.payments (licence_id);

-- 3. Helpers
create function private.pay_deny(p_client uuid, p_business uuid, p_code text, p_msg text, p_ip text, p_rid text, p_ua text, p_detail jsonb default null)
returns jsonb language plpgsql set search_path = '' as $$
begin
  perform public.app_log_event('payment.record', 'denied', p_code, p_business, null, null, p_ip, p_ua, p_rid, p_detail, p_client::text);
  return jsonb_build_object('ok', false, 'code', p_code, 'message', p_msg);
end $$;

-- 4. API key check. Failed attempts are counted per IP; 20 failures in an hour locks that IP out for the rest of the hour.
create function public.app_authenticate_client(p_key_hash text, p_ip text default null, p_request_id text default null, p_user_agent text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_id uuid; v_status text; fails int; k text := coalesce(nullif(p_ip, ''), 'unknown');
begin
  select count(*) into fails from public.rate_limit_hits where bucket = 'payment_badkey' and key = k and at > now() - interval '1 hour';
  if fails >= 20 then
    perform public.app_log_event('payment.auth', 'denied', 'rate_limited', null, null, null, p_ip, p_user_agent, p_request_id);
    return jsonb_build_object('ok', false, 'code', 'rate_limited', 'message', 'Too many failed attempts. Try again later.');
  end if;
  select id, status into v_id, v_status from public.api_clients where key_hash = p_key_hash and deleted_at is null;
  if v_id is null or v_status <> 'active' then
    insert into public.rate_limit_hits (bucket, key) values ('payment_badkey', k);
    perform public.app_log_event('payment.auth', 'denied', case when v_id is null then 'bad_key' else 'client_inactive' end,
      null, null, null, p_ip, p_user_agent, p_request_id, null, v_id::text);
    return jsonb_build_object('ok', false, 'code', 'unauthorized', 'message', 'Invalid or inactive API key');
  end if;
  return jsonb_build_object('ok', true, 'client_id', v_id);
end $$;

-- 5. Record a payment and apply it to the licence.
--    Running paid licence  -> expiry moves on by the period (stacks after current expiry).
--    Running trial         -> trial is superseded; a paid licence starts today and ends one period after the trial's effective end.
--    Expired / no licence  -> a paid licence starts today.
create function public.app_record_payment(
  p_client uuid, p_business_id uuid, p_business_no bigint, p_provider text, p_external_id text, p_amount numeric,
  p_currency text, p_paid_on date, p_period_months int, p_method text, p_note text,
  p_ip text default null, p_request_id text default null, p_user_agent text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  today date := (now() at time zone 'Asia/Kolkata')::date;
  prov text := lower(btrim(coalesce(p_provider, '')));
  ext text := btrim(coalesce(p_external_id, ''));
  curr text := upper(coalesce(nullif(btrim(p_currency), ''), 'INR'));
  paid date := coalesce(p_paid_on, (now() at time zone 'Asia/Kolkata')::date);
  b uuid; pay record; cur_id uuid; cur_plan text; cur_exp date; cur_vu timestamptz; eff date; lid uuid; pid uuid; final_exp date;
begin
  if not exists (select 1 from public.api_clients where id = p_client and status = 'active' and deleted_at is null) then
    return private.pay_deny(p_client, null, 'unauthorized', 'Invalid or inactive API key', p_ip, p_request_id, p_user_agent);
  end if;
  if prov = '' or char_length(prov) > 50 or ext = '' or char_length(ext) > 100 then
    return private.pay_deny(p_client, null, 'invalid_request', 'provider (max 50) and payment_id (max 100) are required', p_ip, p_request_id, p_user_agent);
  end if;
  if p_amount is null or p_amount <= 0 or p_amount > 100000000 then
    return private.pay_deny(p_client, null, 'invalid_request', 'amount must be greater than 0', p_ip, p_request_id, p_user_agent, jsonb_build_object('provider', prov, 'payment_id', ext));
  end if;
  if p_period_months is null or p_period_months < 1 or p_period_months > 120 then
    return private.pay_deny(p_client, null, 'invalid_request', 'period_months must be between 1 and 120', p_ip, p_request_id, p_user_agent, jsonb_build_object('provider', prov, 'payment_id', ext));
  end if;
  if curr !~ '^[A-Z]{3}$' or paid > today + 1 or paid < today - 366 then
    return private.pay_deny(p_client, null, 'invalid_request', 'currency must be a 3-letter code and paid_on within the last year', p_ip, p_request_id, p_user_agent, jsonb_build_object('provider', prov, 'payment_id', ext));
  end if;

  if p_business_id is not null then
    select id into b from public.businesses where id = p_business_id and deleted_at is null;
  elsif p_business_no is not null then
    select id into b from public.businesses where business_no = p_business_no and deleted_at is null;
  end if;
  if b is null then
    return private.pay_deny(p_client, null, 'not_found', 'Business not found', p_ip, p_request_id, p_user_agent, jsonb_build_object('provider', prov, 'payment_id', ext));
  end if;

  -- same provider payment id can only be recorded once; a retry with the same details is a harmless repeat
  perform pg_advisory_xact_lock(hashtextextended('pay:' || prov || ':' || ext, 0));
  select * into pay from public.payments where kind = 'payment' and provider = prov and external_id = ext;
  if found then
    if pay.business_id = b and pay.amount = p_amount and pay.period_months = p_period_months then
      perform public.app_log_event('payment.record', 'ok', 'duplicate', b, null, null, p_ip, p_user_agent, p_request_id,
        jsonb_build_object('payment_id', pay.id), p_client::text);
      return jsonb_build_object('ok', true, 'duplicate', true, 'payment_id', pay.id, 'licence_id', pay.licence_id,
        'licence_expiry_date', (select (private.licence_valid_until(pay.licence_id) at time zone 'Asia/Kolkata')::date - 1));
    end if;
    return private.pay_deny(p_client, b, 'conflict', 'This payment id was already recorded with different details', p_ip, p_request_id, p_user_agent, jsonb_build_object('provider', prov, 'payment_id', ext));
  end if;

  perform private.set_context(null, 'service', 'payments_api', p_request_id, p_ip, 'Payment ' || prov || ' ' || ext || ' recorded', p_client::text);

  select id, plan, expiry_date into cur_id, cur_plan, cur_exp
    from public.licences where business_id = b and status = 'active' and deleted_at is null for update;
  if cur_id is not null then
    cur_vu := private.licence_valid_until(cur_id);
    eff := (cur_vu at time zone 'Asia/Kolkata')::date - 1;
  end if;

  if cur_id is not null and now() < cur_vu and cur_plan = 'paid' then
    lid := cur_id;
    update public.licences set expiry_date = (cur_exp + make_interval(months => p_period_months))::date where id = lid;
  else
    if cur_id is not null then
      perform private.set_context(null, 'service', 'payments_api', p_request_id, p_ip, 'Superseded by paid licence (payment ' || prov || ' ' || ext || ')', p_client::text);
      update public.licences set status = 'revoked' where id = cur_id;
      perform private.set_context(null, 'service', 'payments_api', p_request_id, p_ip, 'Payment ' || prov || ' ' || ext || ' recorded', p_client::text);
    end if;
    insert into public.licences (business_id, plan, start_date, expiry_date, status)
      values (b, 'paid', today,
              (case when cur_id is not null and now() < cur_vu then eff else today end + make_interval(months => p_period_months))::date, 'active')
      returning id into lid;
  end if;

  insert into public.payments (business_id, paid_on, amount, status, kind, client_id, provider, external_id, method, currency, period_months, licence_id, note)
    values (b, paid, p_amount, 'paid', 'payment', p_client, prov, ext, nullif(btrim(p_method), ''), curr, p_period_months, lid, nullif(left(btrim(coalesce(p_note, '')), 500), ''))
    returning id into pid;

  final_exp := (private.licence_valid_until(lid) at time zone 'Asia/Kolkata')::date - 1;
  perform public.app_log_event('payment.record', 'ok', null, b, null, null, p_ip, p_user_agent, p_request_id,
    jsonb_build_object('payment_id', pid, 'licence_id', lid, 'licence_expiry_date', final_exp), p_client::text);
  return jsonb_build_object('ok', true, 'duplicate', false, 'payment_id', pid, 'licence_id', lid, 'plan', 'paid', 'licence_expiry_date', final_exp);
end $$;

-- 6. Dashboard commands (app owner only)
create function public.cmd_create_api_client(p_name text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare k text; cid uuid;
begin
  perform private.require_admin();
  if char_length(btrim(coalesce(p_name, ''))) < 2 then raise exception 'A name (at least 2 characters) is required'; end if;
  k := 'ld_' || replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  perform private.begin_command('API client created');
  insert into public.api_clients (name, key_prefix, key_hash, created_by)
    values (btrim(p_name), left(k, 9), encode(sha256(convert_to(k, 'utf8')), 'hex'), auth.uid()) returning id into cid;
  return jsonb_build_object('ok', true, 'client_id', cid, 'api_key', k, 'note', 'Copy this key now. It is not stored and cannot be shown again.');
end $$;

create function public.cmd_set_api_client_status(p_client uuid, p_status text, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r text := private.need_reason(p_reason);
begin
  perform private.require_admin();
  if p_status not in ('active','inactive') then raise exception 'Status must be active or inactive'; end if;
  perform private.begin_command(r);
  update public.api_clients set status = p_status where id = p_client and deleted_at is null and status <> p_status;
  if not found then raise exception 'API client not found or already %', p_status; end if;
  return jsonb_build_object('ok', true);
end $$;

create function public.cmd_reverse_payment(p_payment uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r text := private.need_reason(p_reason); p record; rid uuid;
begin
  perform private.require_admin();
  select * into p from public.payments where id = p_payment and kind = 'payment' and deleted_at is null;
  if not found then raise exception 'Payment not found'; end if;
  if exists (select 1 from public.payments where kind = 'reversal' and reversal_of = p.id) then raise exception 'Payment already reversed'; end if;
  perform private.begin_command(r);
  insert into public.payments (business_id, paid_on, amount, status, kind, reversal_of, provider, external_id, method, currency, licence_id, note)
    values (p.business_id, (now() at time zone 'Asia/Kolkata')::date, p.amount, 'refunded', 'reversal', p.id, p.provider, p.external_id, p.method, p.currency, p.licence_id, r)
    returning id into rid;
  return jsonb_build_object('ok', true, 'reversal_id', rid, 'note', 'The licence was not changed. Adjust or revoke it separately if needed.');
end $$;

select private.lock_api_functions();
