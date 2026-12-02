-- Migration O: limits the app owner sets in Licence Desk instead of in code.
--   platform_settings (one row, overall defaults; blank = no limit):
--     max_businesses_per_person  how many businesses one person may self-register          (default: no limit)
--     max_staff_per_business     how many users (not owners) a business may have/invite     (default: no limit)
--     trial_days                 free trial given at self-registration                      (default: 14)
--     register_attempts_per_hour registration attempts per internet address per hour       (default: 5)
--   Overrides (blank = use the overall default, 0 = no limit):
--     users.max_businesses       for one person
--     businesses.max_staff       for one business
-- The app owner is not held to these limits when adding people; owners and self-registration are.
-- Every change goes through cmd_* (app owner only, reason required) and is audited.

create table public.platform_settings (
  id uuid primary key default gen_random_uuid(),
  singleton boolean not null default true unique check (singleton),
  max_businesses_per_person int check (max_businesses_per_person > 0),
  max_staff_per_business int check (max_staff_per_business > 0),
  trial_days int not null default 14 check (trial_days between 1 and 365),
  register_attempts_per_hour int default 5 check (register_attempts_per_hour > 0),
  updated_at timestamptz not null default now()
);
insert into public.platform_settings default values;
alter table public.platform_settings enable row level security;
create policy platform_settings_read on public.platform_settings for select to authenticated using (true);
grant select on public.platform_settings to authenticated, service_role;
create trigger platform_settings_audit after insert or update or delete on public.platform_settings for each row execute function private.audit_row();
create trigger platform_settings_no_delete before delete on public.platform_settings for each row execute function private.block_hard_delete();
create trigger platform_settings_no_truncate before truncate on public.platform_settings for each statement execute function private.block_log_change();

alter table public.users add column max_businesses int check (max_businesses >= 0);
alter table public.businesses add column max_staff int check (max_staff >= 0);
comment on column public.users.max_businesses is 'Override: null = overall default, 0 = no limit';
comment on column public.businesses.max_staff is 'Override: null = overall default, 0 = no limit';

-- Effective limits (null = no limit).
create function private.business_cap_for(p_user uuid) returns int language sql stable security definer set search_path = '' as $$
  select case when u.max_businesses = 0 then null else coalesce(u.max_businesses, s.max_businesses_per_person) end
    from public.platform_settings s left join public.users u on u.id = p_user limit 1 $$;
create function private.staff_cap_for(p_business uuid) returns int language sql stable security definer set search_path = '' as $$
  select case when b.max_staff = 0 then null else coalesce(b.max_staff, s.max_staff_per_business) end
    from public.platform_settings s left join public.businesses b on b.id = p_business limit 1 $$;
-- Staff = live user memberships + open user invites (owners are not counted).
create function private.staff_count(p_business uuid) returns int language sql stable security definer set search_path = '' as $$
  select (select count(*) from public.memberships where business_id = p_business and role = 'user' and deleted_at is null)::int
       + (select count(*) from public.invites where business_id = p_business and role = 'user' and deleted_at is null and claimed_at is null)::int $$;

-- App owner: change the overall settings.
create function public.cmd_update_platform_settings(p_patch jsonb, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r text := private.need_reason(p_reason); k text;
  allowed text[] := array['max_businesses_per_person','max_staff_per_business','trial_days','register_attempts_per_hour'];
  v jsonb;
begin
  perform private.require_admin();
  for k in select jsonb_object_keys(p_patch) loop
    if not (k = any(allowed)) then raise exception 'Setting % cannot be changed', k; end if;
    v := p_patch->k;
    if jsonb_typeof(v) not in ('number', 'null') or (jsonb_typeof(v) = 'number' and ((v)::text::numeric <= 0 or (v)::text::numeric <> trunc((v)::text::numeric))) then
      raise exception '% must be a whole number above 0, or empty for no limit', replace(k, '_', ' ');
    end if;
  end loop;
  if p_patch ? 'trial_days' and (jsonb_typeof(p_patch->'trial_days') <> 'number' or (p_patch->>'trial_days')::int > 365) then
    raise exception 'Trial days must be between 1 and 365';
  end if;
  perform private.begin_command(r);
  update public.platform_settings s set
    max_businesses_per_person = case when p_patch ? 'max_businesses_per_person' then (p_patch->>'max_businesses_per_person')::int else s.max_businesses_per_person end,
    max_staff_per_business = case when p_patch ? 'max_staff_per_business' then (p_patch->>'max_staff_per_business')::int else s.max_staff_per_business end,
    trial_days = case when p_patch ? 'trial_days' then (p_patch->>'trial_days')::int else s.trial_days end,
    register_attempts_per_hour = case when p_patch ? 'register_attempts_per_hour' then (p_patch->>'register_attempts_per_hour')::int else s.register_attempts_per_hour end,
    updated_at = now();
  return jsonb_build_object('ok', true);
end $$;

-- App owner: one person's business limit (null = overall default, 0 = no limit).
create function public.cmd_set_person_limit(p_user uuid, p_max_businesses int, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r text := private.need_reason(p_reason);
begin
  perform private.require_admin();
  if p_max_businesses is not null and p_max_businesses < 0 then raise exception 'The limit must be 0 (no limit) or more'; end if;
  perform private.begin_command(r);
  update public.users set max_businesses = p_max_businesses where id = p_user and deleted_at is null;
  if not found then raise exception 'User not found'; end if;
  return jsonb_build_object('ok', true);
end $$;

-- Business profile: as migration K, plus max_staff (app owner only; null = overall default, 0 = no limit).
create or replace function public.cmd_update_business(p_business_id uuid, p_patch jsonb)
 returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare k text; allowed text[] := array['name','legal_name','business_type','email','phone','address_line','city','state','pincode','country','gstin','registration_no','website','drive_folder_id','edition','max_staff'];
        is_admin boolean := private.my_role() = 'super_admin';
begin
  if is_admin then null;
  elsif private.owns(p_business_id, false) then null;
  else raise exception 'Not allowed' using errcode = '42501'; end if;
  for k in select jsonb_object_keys(p_patch) loop
    if not (k = any(allowed)) then raise exception 'Field % cannot be changed', k; end if;
  end loop;
  if p_patch ? 'edition' and not is_admin then raise exception 'Only the app owner can change the edition' using errcode = '42501'; end if;
  if p_patch ? 'edition' and coalesce(p_patch->>'edition', '') not in ('offline', 'online', 'both') then raise exception 'Edition must be offline, online or both'; end if;
  if p_patch ? 'max_staff' and not is_admin then raise exception 'Only the app owner can change the staff limit' using errcode = '42501'; end if;
  if p_patch ? 'max_staff' and jsonb_typeof(p_patch->'max_staff') <> 'null'
     and (jsonb_typeof(p_patch->'max_staff') <> 'number' or (p_patch->>'max_staff')::numeric < 0 or (p_patch->>'max_staff')::numeric <> trunc((p_patch->>'max_staff')::numeric)) then
    raise exception 'Staff limit must be empty (default), 0 (no limit) or a whole number';
  end if;
  perform private.begin_command('Business profile updated');
  update public.businesses b set
    name = coalesce(case when p_patch ? 'name' then nullif(btrim(p_patch->>'name'), '') end, b.name),
    legal_name = case when p_patch ? 'legal_name' then nullif(btrim(p_patch->>'legal_name'), '') else b.legal_name end,
    business_type = case when p_patch ? 'business_type' then nullif(btrim(p_patch->>'business_type'), '') else b.business_type end,
    email = case when p_patch ? 'email' then nullif(btrim(p_patch->>'email'), '') else b.email end,
    phone = case when p_patch ? 'phone' then nullif(btrim(p_patch->>'phone'), '') else b.phone end,
    address_line = case when p_patch ? 'address_line' then nullif(btrim(p_patch->>'address_line'), '') else b.address_line end,
    city = case when p_patch ? 'city' then nullif(btrim(p_patch->>'city'), '') else b.city end,
    state = case when p_patch ? 'state' then nullif(btrim(p_patch->>'state'), '') else b.state end,
    pincode = case when p_patch ? 'pincode' then nullif(btrim(p_patch->>'pincode'), '') else b.pincode end,
    country = coalesce(case when p_patch ? 'country' then nullif(btrim(p_patch->>'country'), '') end, b.country),
    gstin = case when p_patch ? 'gstin' then nullif(btrim(p_patch->>'gstin'), '') else b.gstin end,
    registration_no = case when p_patch ? 'registration_no' then nullif(btrim(p_patch->>'registration_no'), '') else b.registration_no end,
    website = case when p_patch ? 'website' then nullif(btrim(p_patch->>'website'), '') else b.website end,
    drive_folder_id = case when p_patch ? 'drive_folder_id' then nullif(btrim(p_patch->>'drive_folder_id'), '') else b.drive_folder_id end,
    edition = case when p_patch ? 'edition' then p_patch->>'edition' else b.edition end,
    max_staff = case when p_patch ? 'max_staff' then (p_patch->>'max_staff')::int else b.max_staff end,
    updated_at = now()
  where b.id = p_business_id and b.deleted_at is null;
  if not found then raise exception 'Business not found'; end if;
  return jsonb_build_object('ok', true);
end $function$;

-- Registration attempts per hour come from the settings (the Edge Function's own number is only a fallback).
create or replace function public.app_rate_limit(p_bucket text, p_key text, p_limit int, p_window_minutes int)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare n int; lim int := p_limit;
begin
  if p_bucket = 'register' then
    select register_attempts_per_hour into lim from public.platform_settings limit 1;
    if lim is null then return jsonb_build_object('ok', true); end if;   -- no limit
  end if;
  select count(*) into n from public.rate_limit_hits
   where bucket = p_bucket and key = p_key and at > now() - make_interval(mins => p_window_minutes);
  insert into public.rate_limit_hits (bucket, key) values (p_bucket, p_key);
  if n >= lim then
    return jsonb_build_object('ok', false, 'code', 'rate_limited', 'message', 'Too many attempts. Try again later.');
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- Registration: as migration N, plus the person's business limit and the trial length from the settings.
create or replace function public.app_register_business(p_user_id uuid, p_name text, p_email text, p_phone text, p_business_name text, p_trial_days integer, p_ip text default null, p_request_id text default null, p_user_agent text default null, p_client_id text default null, p_edition text default 'offline')
 returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare bid uuid; bno bigint; em text := lower(btrim(coalesce(p_email, ''))); today date := (now() at time zone 'Asia/Kolkata')::date;
        u record; ed text := coalesce(nullif(btrim(p_edition), ''), 'offline'); cap int; owned int; trial int;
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
  cap := private.business_cap_for(p_user_id);
  if cap is not null then
    select count(*) into owned from public.memberships where user_id = p_user_id and role = 'business_owner' and deleted_at is null;
    if owned >= cap then
      perform private.log_event('register.attempt', 'blocked', 'too_many_businesses', null, p_user_id, jsonb_build_object('limit', cap));
      return jsonb_build_object('ok', false, 'code', 'too_many_businesses',
        'message', format('You can register up to %s businesses. Contact the app owner to add more.', cap));
    end if;
  end if;
  select coalesce(trial_days, p_trial_days, 14) into trial from public.platform_settings limit 1;
  if u.id is null then
    insert into public.users (id, name, email, phone, role, status) values (p_user_id, btrim(p_name), em, p_phone, 'user', 'active');
  end if;
  insert into public.businesses (name, edition) values (btrim(p_business_name), ed) returning id, business_no into bid, bno;
  insert into public.memberships (user_id, business_id, role) values (p_user_id, bid, 'business_owner');
  update public.businesses set owner_id = p_user_id where id = bid;
  insert into public.licences (business_id, plan, start_date, expiry_date, status) values (bid, 'trial', today, today + greatest(trial, 1), 'active');
  perform private.log_event('register.succeeded', 'succeeded', null, bid, p_user_id, jsonb_build_object('ua', p_user_agent, 'trial_days', trial, 'edition', ed));
  return jsonb_build_object('ok', true, 'business_id', bid, 'business_no', bno, 'edition', ed, 'trial_days', trial);
end $function$;

-- Enrolment: as migration L, plus the business's staff limit for users added by a business owner.
create or replace function public.app_create_invite(p_actor uuid, p_business_id uuid, p_email text, p_name text default null, p_phone text default null,
  p_role text default 'user', p_ip text default null, p_request_id text default null, p_user_agent text default null, p_client_id text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare a record; em text := lower(btrim(coalesce(p_email, ''))); st jsonb; iid uuid; eu uuid; mid uuid; is_owner boolean; cap int;
begin
  perform private.set_context(p_actor, 'service', 'edge:enrol-user', p_request_id, p_ip, 'User enrolled', p_client_id);
  select id, role into a from public.users where id = p_actor and deleted_at is null and status = 'active';
  if not found then
    perform private.log_event('enrol.attempt', 'denied', 'no_profile', p_business_id, p_actor, null);
    return jsonb_build_object('ok', false, 'code', 'forbidden', 'message', 'Not allowed.');
  end if;
  st := private.access_state(p_actor, p_business_id);
  select exists (select 1 from public.memberships where user_id = p_actor and business_id = p_business_id
                  and role = 'business_owner' and deleted_at is null and status = 'active') into is_owner;
  if a.role = 'super_admin' then null;
  elsif is_owner and st->>'mode' = 'full' then null;
  else
    perform private.log_event('enrol.attempt', 'denied', coalesce(st->>'reason', 'role'), p_business_id, p_actor, null);
    return jsonb_build_object('ok', false, 'code', case when st->>'mode' = 'read_only' then 'read_only' else 'forbidden' end, 'message', 'You cannot add users right now.');
  end if;
  if p_role not in ('user','business_owner') or (p_role = 'business_owner' and a.role <> 'super_admin') then
    perform private.log_event('enrol.attempt', 'denied', 'bad_role', p_business_id, p_actor, null);
    return jsonb_build_object('ok', false, 'code', 'forbidden', 'message', 'Invalid role.');
  end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    return jsonb_build_object('ok', false, 'code', 'invalid_email', 'message', 'Enter a valid email.');
  end if;
  if not exists (select 1 from public.businesses where id = p_business_id and deleted_at is null) then
    return jsonb_build_object('ok', false, 'code', 'not_found', 'message', 'Business not found.');
  end if;
  if exists (select 1 from public.users where lower(email) = em and deleted_at is not null) then
    perform private.log_event('enrol.attempt', 'blocked', 'account_deleted', p_business_id, p_actor, null);
    return jsonb_build_object('ok', false, 'code', 'account_deleted', 'message', 'That person''s account is deleted. Ask the app owner to restore it.');
  end if;
  select id into eu from public.users where lower(email) = em and deleted_at is null;
  if eu is not null and exists (select 1 from public.memberships where user_id = eu and business_id = p_business_id and deleted_at is null) then
    perform private.log_event('enrol.attempt', 'blocked', 'already_member', p_business_id, p_actor, null);
    return jsonb_build_object('ok', false, 'code', 'already_member', 'message', 'That person already belongs to this business.');
  end if;
  if eu is null and exists (select 1 from public.invites where business_id = p_business_id and lower(email) = em and deleted_at is null and claimed_at is null) then
    perform private.log_event('enrol.attempt', 'blocked', 'already_invited', p_business_id, p_actor, null);
    return jsonb_build_object('ok', false, 'code', 'already_invited', 'message', 'That email already has an open invite to this business.');
  end if;
  if p_role = 'user' and a.role <> 'super_admin' then
    cap := private.staff_cap_for(p_business_id);
    if cap is not null and private.staff_count(p_business_id) >= cap then
      perform private.log_event('enrol.attempt', 'blocked', 'staff_limit', p_business_id, p_actor, jsonb_build_object('limit', cap));
      return jsonb_build_object('ok', false, 'code', 'staff_limit',
        'message', format('This business can have up to %s users. Remove someone or contact the app owner to raise the limit.', cap));
    end if;
  end if;
  if eu is not null then
    insert into public.memberships (user_id, business_id, role) values (eu, p_business_id, p_role) returning id into mid;
    if p_role = 'business_owner' then
      update public.businesses set owner_id = eu where id = p_business_id and owner_id is null;
    end if;
    perform private.log_event('enrol.member_added', 'succeeded', null, p_business_id, p_actor, jsonb_build_object('membership_id', mid, 'user_id', eu));
    return jsonb_build_object('ok', true, 'member_added', true, 'membership_id', mid);
  end if;
  insert into public.invites (business_id, email, name, phone, role) values (p_business_id, em, nullif(btrim(p_name), ''), nullif(btrim(p_phone), ''), p_role) returning id into iid;
  perform private.log_event('enrol.created', 'succeeded', null, p_business_id, p_actor, jsonb_build_object('invite_id', iid));
  return jsonb_build_object('ok', true, 'invite_id', iid);
end $$;

revoke all on function private.business_cap_for(uuid), private.staff_cap_for(uuid), private.staff_count(uuid) from public, anon, authenticated;
select private.lock_api_functions();
