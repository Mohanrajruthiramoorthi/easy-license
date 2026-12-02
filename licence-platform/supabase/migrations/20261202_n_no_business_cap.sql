-- Migration N: no limit on how many businesses one person can register (the cap of 3 owned businesses is removed).
-- Same as migration M otherwise. The per-IP attempt limit in the register Edge Function (anti-spam) stays.

create or replace function public.app_register_business(p_user_id uuid, p_name text, p_email text, p_phone text, p_business_name text, p_trial_days integer, p_ip text default null, p_request_id text default null, p_user_agent text default null, p_client_id text default null, p_edition text default 'offline')
 returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare bid uuid; bno bigint; em text := lower(btrim(coalesce(p_email, ''))); today date := (now() at time zone 'Asia/Kolkata')::date;
        u record; ed text := coalesce(nullif(btrim(p_edition), ''), 'offline');
begin
  perform private.set_context(p_user_id, 'service', 'edge:register', p_request_id, p_ip, 'Self registration', p_client_id);
  select id, deleted_at into u from public.users where id = p_user_id;
  if found and u.deleted_at is not null then
    perform private.log_event('register.attempt', 'blocked', 'account_deactivated', null, p_user_id, null);
    return jsonb_build_object('ok', false, 'code', 'account_deactivated', 'message', 'This account has been deactivated. Contact support.');
  end if;
  if char_length(btrim(coalesce(p_business_name, ''))) < 2 or char_length(btrim(coalesce(p_name, ''))) < 2 then
    perform private.log_event('register.attempt', 'failed', 'invalid_input', null, p_user_id, null);
    return jsonb_build_object('ok', false, 'code', 'invalid_input', 'message', 'Name and business name are required.');
  end if;
  if ed not in ('offline', 'online', 'both') then
    perform private.log_event('register.attempt', 'failed', 'invalid_edition', null, p_user_id, null);
    return jsonb_build_object('ok', false, 'code', 'invalid_input', 'message', 'Edition must be offline, online or both.');
  end if;
  if u.id is null then
    insert into public.users (id, name, email, phone, role, status) values (p_user_id, btrim(p_name), em, p_phone, 'user', 'active');
  end if;
  insert into public.businesses (name, edition) values (btrim(p_business_name), ed) returning id, business_no into bid, bno;
  insert into public.memberships (user_id, business_id, role) values (p_user_id, bid, 'business_owner');
  update public.businesses set owner_id = p_user_id where id = bid;
  insert into public.licences (business_id, plan, start_date, expiry_date, status) values (bid, 'trial', today, today + greatest(p_trial_days, 1), 'active');
  perform private.log_event('register.succeeded', 'succeeded', null, bid, p_user_id, jsonb_build_object('ua', p_user_agent, 'trial_days', p_trial_days, 'edition', ed));
  return jsonb_build_object('ok', true, 'business_id', bid, 'business_no', bno, 'edition', ed);
end $function$;

select private.lock_api_functions();
