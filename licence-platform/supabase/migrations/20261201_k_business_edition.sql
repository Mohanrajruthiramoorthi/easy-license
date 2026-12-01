-- Migration K: every business says which edition it is licensed for.
--   offline = the mobile app (local data on the phone)
--   online  = the web app (data on Supabase)
--   both    = either
-- Existing businesses become 'offline'. Only the app owner (super_admin) can change it; business owners cannot.
-- my_context() now returns the edition with each business so apps can check it.

alter table public.businesses add column if not exists edition text not null default 'offline';
alter table public.businesses drop constraint if exists businesses_edition_check;
alter table public.businesses add constraint businesses_edition_check check (edition in ('offline', 'online', 'both'));

-- my_context: unchanged except 'edition' in each business object
create or replace function public.my_context()
 returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare uid uuid := auth.uid(); u record; st jsonb; s jsonb; r record; arr jsonb := '[]'::jsonb;
        best_rank int := -1; rk int; best_mode text := 'blocked'; best_reason text := 'no_membership'; best_vu jsonb;
begin
  if uid is null then return jsonb_build_object('mode','blocked','reason','not_signed_in','memberships','[]'::jsonb); end if;
  select id, name, email, phone, role, status into u from public.users where id = uid and deleted_at is null;
  if u.id is null then
    return jsonb_build_object('mode','blocked','reason','no_profile','profile',null,'memberships','[]'::jsonb);
  end if;
  st := private.access_state(uid, null);
  if st->>'mode' = 'blocked' then
    if not exists (select 1 from public.event_log where event = 'access.denied' and user_id = uid and business_id is null
                    and reason = st->>'reason' and at > now() - interval '1 hour') then
      perform private.log_event('access.denied', 'denied', st->>'reason', null, uid, null);
    end if;
    return jsonb_build_object('mode','blocked','reason',st->>'reason','memberships','[]'::jsonb,
      'profile', jsonb_build_object('id',u.id,'name',u.name,'email',u.email,'phone',u.phone,'role',u.role,'status',u.status));
  end if;
  if u.role = 'super_admin' then
    return jsonb_build_object('mode','full','reason','ok','memberships','[]'::jsonb,
      'profile', jsonb_build_object('id',u.id,'name',u.name,'email',u.email,'phone',u.phone,'role',u.role,'status',u.status));
  end if;
  for r in select m.id as mid, m.role as mrole, m.status as mstatus, b.id as bid, b.business_no, b.name as bname, b.edition as bedition
             from public.memberships m join public.businesses b on b.id = m.business_id
            where m.user_id = uid and m.deleted_at is null and b.deleted_at is null order by b.business_no loop
    s := private.access_state(uid, r.bid);
    arr := arr || jsonb_build_array(jsonb_build_object('membership_id', r.mid, 'role', r.mrole,
      'business', jsonb_build_object('id', r.bid, 'business_no', r.business_no, 'name', r.bname, 'edition', r.bedition),
      'mode', s->>'mode', 'reason', s->>'reason', 'valid_until', s->'valid_until'));
    rk := case s->>'mode' when 'full' then 2 when 'read_only' then 1 else 0 end;
    if rk > best_rank then best_rank := rk; best_mode := s->>'mode'; best_reason := s->>'reason'; best_vu := s->'valid_until'; end if;
    if s->>'mode' = 'blocked' and not exists (select 1 from public.event_log where event = 'access.denied' and user_id = uid
         and business_id = r.bid and reason = s->>'reason' and at > now() - interval '1 hour') then
      perform private.log_event('access.denied', 'denied', s->>'reason', r.bid, uid, null);
    end if;
  end loop;
  return jsonb_build_object('mode', best_mode, 'reason', best_reason, 'valid_until', best_vu, 'memberships', arr,
    'profile', jsonb_build_object('id',u.id,'name',u.name,'email',u.email,'phone',u.phone,'role',u.role,'status',u.status));
end $function$;

-- cmd_create_business: unchanged except edition from p_profile ('offline' when not given)
create or replace function public.cmd_create_business(p_name text, p_owner_email text, p_owner_name text default null, p_owner_phone text default null, p_profile jsonb default '{}'::jsonb)
 returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare bid uuid; bno bigint; em text := lower(btrim(coalesce(p_owner_email, ''))); eu uuid; mid uuid;
        ed text := coalesce(nullif(btrim(p_profile->>'edition'), ''), 'offline');
begin
  perform private.require_admin();
  perform private.begin_command('Business created by app owner');
  if char_length(btrim(coalesce(p_name, ''))) < 2 then raise exception 'Business name is required'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'A valid owner email is required'; end if;
  if ed not in ('offline', 'online', 'both') then raise exception 'Edition must be offline, online or both'; end if;
  insert into public.businesses (name, legal_name, business_type, email, phone, address_line, city, state, pincode, country, gstin, registration_no, website, edition)
  values (btrim(p_name), nullif(btrim(p_profile->>'legal_name'), ''), nullif(btrim(p_profile->>'business_type'), ''),
    nullif(btrim(p_profile->>'email'), ''), nullif(btrim(p_profile->>'phone'), ''), nullif(btrim(p_profile->>'address_line'), ''),
    nullif(btrim(p_profile->>'city'), ''), nullif(btrim(p_profile->>'state'), ''), nullif(btrim(p_profile->>'pincode'), ''),
    coalesce(nullif(btrim(p_profile->>'country'), ''), 'IN'), nullif(btrim(p_profile->>'gstin'), ''),
    nullif(btrim(p_profile->>'registration_no'), ''), nullif(btrim(p_profile->>'website'), ''), ed)
  returning id, business_no into bid, bno;
  select id into eu from public.users where lower(email) = em and deleted_at is null;
  if eu is not null then
    insert into public.memberships (user_id, business_id, role) values (eu, bid, 'business_owner') returning id into mid;
    update public.businesses set owner_id = eu where id = bid;
    return jsonb_build_object('ok', true, 'business_id', bid, 'business_no', bno, 'owner_added', true);
  end if;
  insert into public.invites (business_id, email, name, phone, role) values (bid, em, nullif(btrim(p_owner_name), ''), nullif(btrim(p_owner_phone), ''), 'business_owner');
  return jsonb_build_object('ok', true, 'business_id', bid, 'business_no', bno, 'owner_added', false);
end $function$;

-- cmd_update_business: unchanged except 'edition', which only the app owner may change
create or replace function public.cmd_update_business(p_business_id uuid, p_patch jsonb)
 returns jsonb language plpgsql security definer set search_path to ''
as $function$
declare k text; allowed text[] := array['name','legal_name','business_type','email','phone','address_line','city','state','pincode','country','gstin','registration_no','website','drive_folder_id','edition'];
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
    updated_at = now()
  where b.id = p_business_id and b.deleted_at is null;
  if not found then raise exception 'Business not found'; end if;
  return jsonb_build_object('ok', true);
end $function$;

-- app_register_business: unchanged except the new last parameter p_edition (default 'offline').
-- The old 10-argument version is replaced so calls stay unambiguous; existing callers keep working.
drop function if exists public.app_register_business(uuid, text, text, text, text, integer, text, text, text, text);
create function public.app_register_business(p_user_id uuid, p_name text, p_email text, p_phone text, p_business_name text, p_trial_days integer, p_ip text default null, p_request_id text default null, p_user_agent text default null, p_client_id text default null, p_edition text default 'offline')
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
  if not found then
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
