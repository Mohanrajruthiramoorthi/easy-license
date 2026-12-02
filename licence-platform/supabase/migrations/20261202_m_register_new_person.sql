-- Migration M: fix self-registration for people who have no profile yet.
-- app_register_business decided whether to create the profile with "if not found", but FOUND by then came from the
-- count(*) of owned businesses (always true), so the profile was never created and the membership insert failed
-- (memberships_user_id_fkey). Seen 28 Nov and 1 Dec 2026 (9 attempts). Only that condition changes.

create or replace function public.app_register_business(p_user_id uuid, p_name text, p_email text, p_phone text, p_business_name text, p_trial_days integer, p_ip text default null, p_request_id text default null, p_user_agent text default null, p_client_id text default null, p_edition text default 'offline')
 returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare bid uuid; bno bigint; em text := lower(btrim(coalesce(p_email, ''))); today date := (now() at time zone 'Asia/Kolkata')::date;
        u record; owned int; ed text := coalesce(nullif(btrim(p_edition), ''), 'offline');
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
  select count(*) into owned from public.memberships where user_id = p_user_id and role = 'business_owner' and deleted_at is null;
  if owned >= 3 then
    perform private.log_event('register.attempt', 'blocked', 'too_many_businesses', null, p_user_id, null);
    return jsonb_build_object('ok', false, 'code', 'too_many_businesses', 'message', 'You already own the maximum number of self-registered businesses. Contact support to add more.');
  end if;
  if u.id is null then   -- was "if not found", which tested the count above (always found), so new people never got a profile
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
