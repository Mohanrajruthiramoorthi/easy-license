-- Migration J: event_log only accepts outcomes succeeded|failed|blocked|denied|info; use 'succeeded' for recorded payments.
create or replace function public.app_record_payment(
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
      perform public.app_log_event('payment.record', 'succeeded', 'duplicate', b, null, null, p_ip, p_user_agent, p_request_id,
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
  perform public.app_log_event('payment.record', 'succeeded', null, b, null, null, p_ip, p_user_agent, p_request_id,
    jsonb_build_object('payment_id', pid, 'licence_id', lid, 'licence_expiry_date', final_exp), p_client::text);
  return jsonb_build_object('ok', true, 'duplicate', false, 'payment_id', pid, 'licence_id', lid, 'plan', 'paid', 'licence_expiry_date', final_exp);
end $$;

select private.lock_api_functions();
