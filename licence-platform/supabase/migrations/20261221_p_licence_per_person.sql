-- Migration P: a licence belongs to a person in a business (a membership), not to the business.
--  * every owner and every user has their own licence in each business they belong to
--  * users never get a trial; only an owner gets one, once per person, on first sign-in / registration
--  * if the owner's licence lapses, every user in that business is blocked (the owner is read-only, as before)
--  * the owner pays for each user: the payment API names the person (by email). Someone who has not signed in yet
--    is paid for in advance against their invite; it starts the day they join.
--  * existing owners keep what their business had; existing users get one free paid month.

-- 1. Columns and keys
alter table public.memberships add constraint memberships_id_business_key unique (id, business_id);
alter table public.licences add column membership_id uuid, add column invite_id uuid, add column credit_months int;
alter table public.licences add constraint licences_invite_fk foreign key (invite_id) references public.invites(id);
alter table public.payments
  add column membership_id uuid references public.memberships(id),
  add column invite_id uuid references public.invites(id);
create index payments_membership_id_idx on public.payments (membership_id);
create index payments_invite_id_idx on public.payments (invite_id);

-- 2. Existing business licences move to the business owner
select private.set_context(null, 'system', 'migration', null, null, 'Licence moved from the business to its owner (migration P)');
update public.licences l set membership_id = (
  select m.id from public.memberships m
   where m.business_id = l.business_id and m.role = 'business_owner'
   order by (m.deleted_at is null) desc, (m.user_id = b.owner_id) desc, m.created_at limit 1)
from public.businesses b where b.id = l.business_id;

alter table public.licences
  add constraint licences_holder_chk check ((membership_id is not null) <> (invite_id is not null)),
  add constraint licences_credit_chk check (credit_months is null or (status = 'pending' and credit_months between 1 and 1200)),
  add constraint licences_membership_fk foreign key (membership_id, business_id) references public.memberships (id, business_id);
create index licences_membership_id_idx on public.licences (membership_id);
create index licences_invite_id_idx on public.licences (invite_id);
drop index public.licences_one_active_per_business;
create unique index licences_one_active_per_membership on public.licences (membership_id)
  where status = 'active' and deleted_at is null and membership_id is not null;
create unique index licences_one_live_per_invite on public.licences (invite_id)
  where status in ('active', 'pending') and deleted_at is null and invite_id is not null;

-- 3. Expiry maths: holds on the licence, the person (this membership or all their businesses), the business, or the owner all count
create or replace function private.licence_valid_until(p_licence uuid) returns timestamptz
language plpgsql stable security definer set search_path = '' as $$
declare
  l record; tz text := private.licence_tz(); v_start timestamptz; v_end timestamptz;
  isl tstzrange; s timestamptz; e timestamptz; local_ts timestamp;
begin
  select li.start_date, li.expiry_date, li.business_id, li.membership_id, m.user_id as person_id, b.owner_id, om.id as owner_mid into l
    from public.licences li
    join public.businesses b on b.id = li.business_id
    left join public.memberships m on m.id = li.membership_id
    left join public.memberships om on om.business_id = li.business_id and om.user_id = b.owner_id and om.deleted_at is null
   where li.id = p_licence;
  if not found then return null; end if;
  v_start := l.start_date::timestamp at time zone tz;
  v_end := (l.expiry_date + 1)::timestamp at time zone tz;
  for isl in
    select unnest(range_agg(tstzrange(h.placed_at,
             least(coalesce(h.released_at, 'infinity'::timestamptz), coalesce(h.release_at, 'infinity'::timestamptz), now()), '[)')))
      from public.holds h
     where h.rollover and (
           (h.target_type = 'licence' and h.target_id = p_licence)
        or (h.target_type = 'business' and h.target_id = l.business_id)
        or (h.target_type = 'user' and h.target_id in (l.person_id, l.owner_id))
        or (h.target_type = 'membership' and h.target_id in (l.membership_id, l.owner_mid)))
  loop
    s := greatest(lower(isl), v_start); e := upper(isl);
    if e <= s then continue; end if;
    if s >= v_end then exit; end if;
    v_end := v_end + (e - s);
  end loop;
  local_ts := v_end at time zone tz;
  if local_ts::time <> time '00:00' then local_ts := (local_ts::date + 1)::timestamp; end if;
  return local_ts at time zone tz;
end $$;

create function private.current_membership_licence_id(p_membership uuid) returns uuid
language sql stable security definer set search_path = '' as $$
  select li.id from public.licences li
   where li.membership_id = p_membership and li.deleted_at is null and li.status = 'active'
   order by private.licence_valid_until(li.id) desc nulls last limit 1
$$;

-- 4. Access: own licence per business; a lapsed owner licence blocks the users of that business
create or replace function private.access_state(p_user uuid, p_business uuid default null) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare u record; m record; b record; om record; lic uuid; olic uuid; vu timestamptz; is_owner boolean;
begin
  select id, role, status, deleted_at into u from public.users where id = p_user;
  if not found or u.deleted_at is not null then return jsonb_build_object('mode','blocked','reason','no_profile'); end if;
  if u.status <> 'active' then return jsonb_build_object('mode','blocked','reason','user_inactive'); end if;
  if u.role = 'super_admin' then return jsonb_build_object('mode','full','reason','ok'); end if;
  if private.open_hold_exists('user', u.id) then return jsonb_build_object('mode','blocked','reason','user_held'); end if;
  if p_business is null then return jsonb_build_object('mode','full','reason','ok'); end if;
  select id, status, role into m from public.memberships where user_id = p_user and business_id = p_business and deleted_at is null;
  if not found then return jsonb_build_object('mode','blocked','reason','not_member'); end if;
  if m.status <> 'active' then return jsonb_build_object('mode','blocked','reason','membership_inactive'); end if;
  if private.open_hold_exists('membership', m.id) then return jsonb_build_object('mode','blocked','reason','membership_held'); end if;
  select id, owner_id, deleted_at into b from public.businesses where id = p_business;
  if not found or b.deleted_at is not null then return jsonb_build_object('mode','blocked','reason','business_deleted'); end if;
  if private.open_hold_exists('business', b.id) then return jsonb_build_object('mode','blocked','reason','business_held'); end if;
  if b.owner_id is not null then
    if private.open_hold_exists('user', b.owner_id) then return jsonb_build_object('mode','blocked','reason','owner_held'); end if;
    select id into om from public.memberships where user_id = b.owner_id and business_id = b.id and deleted_at is null;
    if om.id is not null and private.open_hold_exists('membership', om.id) then
      return jsonb_build_object('mode','blocked','reason','owner_held');
    end if;
  end if;
  is_owner := m.role = 'business_owner';

  -- an ordinary user depends on the owner's licence: if it has lapsed, the whole business is blocked for them
  if not is_owner then
    olic := case when om.id is null then null else private.current_membership_licence_id(om.id) end;
    if olic is null or now() >= private.licence_valid_until(olic) then
      return jsonb_build_object('mode','blocked','reason','owner_licence_lapsed');
    end if;
    if private.open_hold_exists('licence', olic) then return jsonb_build_object('mode','blocked','reason','owner_held'); end if;
  end if;

  lic := private.current_membership_licence_id(m.id);
  if lic is null then
    return jsonb_build_object('mode', case when is_owner then 'read_only' else 'blocked' end, 'reason',
      case when exists (select 1 from public.licences where membership_id = m.id and deleted_at is null and status = 'pending') then 'licence_pending'
           when exists (select 1 from public.licences where membership_id = m.id and deleted_at is null and status = 'revoked') then 'licence_revoked'
           else 'no_licence' end);
  end if;
  if private.open_hold_exists('licence', lic) then return jsonb_build_object('mode','blocked','reason','licence_held'); end if;
  vu := private.licence_valid_until(lic);
  if now() >= vu then return jsonb_build_object('mode','read_only','reason','licence_expired','licence_id',lic); end if;
  return jsonb_build_object('mode','full','reason','ok','licence_id',lic,'valid_until',vu);
end $$;
drop function private.current_licence_id(uuid);

create or replace view public.licence_overview with (security_invoker = true) as
select l.id, l.business_id, l.start_date, l.expiry_date, l.plan, l.status, l.created_at, l.deleted_at,
  v.valid_until,
  case when v.valid_until is null then l.expiry_date else ((v.valid_until at time zone 'Asia/Kolkata')::date - 1) end as effective_expiry_date,
  case when v.valid_until is null then 0 else ((v.valid_until at time zone 'Asia/Kolkata')::date - 1) - l.expiry_date end as paused_days,
  private.open_hold_exists('licence', l.id) as is_held,
  case when l.deleted_at is not null then 'deleted'
       when l.status = 'revoked' then 'revoked'
       when l.status = 'pending' then 'pending'
       when private.open_hold_exists('licence', l.id) then 'held'
       when now() >= v.valid_until then 'expired'
       else 'active' end as state,
  l.membership_id, l.invite_id, l.credit_months
from public.licences l
cross join lateral (select private.licence_valid_until(l.id) as valid_until) v;
grant select on public.licence_overview to authenticated;

-- 5. Trial rules: owners only, once per person, never for users
create function private.person_had_trial(p_user uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.licences li join public.memberships m on m.id = li.membership_id
                  where m.user_id = p_user and li.plan = 'trial') $$;

create function private.grant_owner_trial(p_membership uuid, p_days int default null) returns uuid
language plpgsql security definer set search_path = '' as $$
declare m record; d int; lid uuid; today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  select id, user_id, business_id, role into m from public.memberships where id = p_membership and deleted_at is null;
  if not found or m.role <> 'business_owner' then return null; end if;
  if exists (select 1 from public.licences where membership_id = m.id and deleted_at is null and status in ('active', 'pending')) then return null; end if;
  if private.person_had_trial(m.user_id) then return null; end if;
  select coalesce(trial_days, p_days, 14) into d from public.platform_settings limit 1;
  d := greatest(coalesce(d, p_days, 14), 1);
  insert into public.licences (business_id, membership_id, plan, start_date, expiry_date, status)
    values (m.business_id, m.id, 'trial', today, today + d, 'active') returning id into lid;
  return lid;
end $$;

-- 6. App owner adds a licence for one person (or for someone invited who has not signed in yet)
drop function public.cmd_create_licence(uuid, text, date, date, text);
create function public.cmd_create_licence(p_membership uuid, p_plan text, p_start date, p_expiry date, p_reason text default null, p_invite uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare lid uuid; old_id uuid; m record; i record; bid uuid; person uuid; is_owner boolean; why text;
begin
  perform private.require_admin();
  if p_plan not in ('trial','paid') then raise exception 'Plan must be trial or paid'; end if;
  if p_start is null or p_expiry is null or p_expiry < p_start then raise exception 'Expiry must be on or after start'; end if;
  if (p_membership is null) = (p_invite is null) then raise exception 'Choose one person'; end if;
  if p_membership is not null then
    select id, business_id, user_id, role into m from public.memberships where id = p_membership and deleted_at is null;
    if not found then raise exception 'Person not found in that business'; end if;
    bid := m.business_id; person := m.user_id; is_owner := m.role = 'business_owner';
  else
    select id, business_id, email, role into i from public.invites where id = p_invite and deleted_at is null and claimed_at is null;
    if not found then raise exception 'Open invite not found'; end if;
    bid := i.business_id; is_owner := i.role = 'business_owner';
    select id into person from public.users where lower(email) = lower(i.email) and deleted_at is null;
  end if;
  if p_plan = 'trial' then
    if not is_owner then raise exception 'Only a business owner can have a trial. Users need a paid licence.'; end if;
    if person is not null and private.person_had_trial(person) then raise exception 'This person has already had a trial licence'; end if;
  end if;
  why := coalesce(nullif(btrim(p_reason), ''), 'Licence created by app owner');
  perform private.begin_command(why);
  if p_membership is not null then
    select id into old_id from public.licences where membership_id = p_membership and status = 'active' and deleted_at is null for update;
  else
    select id into old_id from public.licences where invite_id = p_invite and status in ('active', 'pending') and deleted_at is null for update;
  end if;
  if old_id is not null then
    perform private.begin_command('Superseded by a new ' || p_plan || ' licence');
    update public.licences set status = 'revoked', credit_months = null where id = old_id;
    perform private.begin_command(why);
  end if;
  insert into public.licences (business_id, membership_id, invite_id, plan, start_date, expiry_date, status)
    values (bid, p_membership, p_invite, p_plan, p_start, p_expiry, 'active') returning id into lid;
  return jsonb_build_object('ok', true, 'licence_id', lid, 'superseded', old_id);
end $$;

-- 7. Self registration: the owner gets a trial only if this is their first (no earlier trial for this person)
create or replace function public.app_register_business(p_user_id uuid, p_name text, p_email text, p_phone text, p_business_name text, p_trial_days integer,
  p_ip text default null, p_request_id text default null, p_user_agent text default null, p_client_id text default null, p_edition text default 'offline')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare bid uuid; bno bigint; em text := lower(btrim(coalesce(p_email, ''))); mid uuid; tl uuid; trial int;
        u record; ed text := coalesce(nullif(btrim(p_edition), ''), 'offline'); cap int; owned int;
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
  select greatest(coalesce(trial_days, p_trial_days, 14), 1) into trial from public.platform_settings limit 1;
  trial := coalesce(trial, greatest(coalesce(p_trial_days, 14), 1));
  if u.id is null then
    insert into public.users (id, name, email, phone, role, status) values (p_user_id, btrim(p_name), em, p_phone, 'user', 'active');
  end if;
  insert into public.businesses (name, edition) values (btrim(p_business_name), ed) returning id, business_no into bid, bno;
  insert into public.memberships (user_id, business_id, role) values (p_user_id, bid, 'business_owner') returning id into mid;
  update public.businesses set owner_id = p_user_id where id = bid;
  tl := private.grant_owner_trial(mid, p_trial_days);
  perform private.log_event('register.succeeded', 'succeeded', null, bid, p_user_id, jsonb_build_object('ua', p_user_agent, 'trial_days', case when tl is null then 0 else trial end, 'edition', ed));
  return jsonb_build_object('ok', true, 'business_id', bid, 'business_no', bno, 'edition', ed, 'trial_days', case when tl is null then 0 else trial end);
end $$;

-- 8. Claiming an invite: licences and prepaid credit waiting on the invite move to the new member; a first-time owner gets a trial
create or replace function public.app_claim_invite(p_user_id uuid, p_email text, p_name text default null, p_phone text default null,
  p_ip text default null, p_request_id text default null, p_user_agent text default null, p_client_id text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare inv record; em text := lower(btrim(coalesce(p_email, ''))); u record; claimed int := 0; first_biz uuid; mid uuid;
        today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  perform private.set_context(p_user_id, 'service', 'edge:claim-profile', p_request_id, p_ip, 'Invite claimed', p_client_id);
  select id, deleted_at into u from public.users where id = p_user_id;
  if found and u.deleted_at is not null then
    perform private.log_event('invite.claim', 'blocked', 'account_deactivated', null, p_user_id, null);
    return jsonb_build_object('ok', false, 'code', 'account_deactivated', 'message', 'This account has been deactivated. Contact support.');
  end if;
  if not exists (select 1 from public.invites where lower(email) = em and deleted_at is null and claimed_at is null) then
    if found then return jsonb_build_object('ok', true, 'code', 'already_claimed'); end if;
    perform private.log_event('invite.claim', 'blocked', 'no_invite', null, p_user_id, null);
    return jsonb_build_object('ok', false, 'code', 'no_invite', 'message', 'No invite found for this email.');
  end if;
  if not found then
    select * into inv from public.invites where lower(email) = em and deleted_at is null and claimed_at is null order by created_at limit 1;
    insert into public.users (id, name, email, phone, role, status)
    values (p_user_id, coalesce(nullif(btrim(inv.name), ''), nullif(btrim(p_name), ''), split_part(em, '@', 1)), em, coalesce(inv.phone, p_phone), 'user', 'active');
  end if;
  for inv in select * from public.invites where lower(email) = em and deleted_at is null and claimed_at is null order by created_at loop
    select id into mid from public.memberships where user_id = p_user_id and business_id = inv.business_id and deleted_at is null;
    if mid is null then
      insert into public.memberships (user_id, business_id, role) values (p_user_id, inv.business_id, inv.role) returning id into mid;
      if inv.role = 'business_owner' then
        update public.businesses set owner_id = p_user_id where id = inv.business_id and owner_id is null;
      end if;
    end if;
    -- licences and prepaid credit that were waiting on this invite now belong to the person
    if not exists (select 1 from public.licences where membership_id = mid and status = 'active' and deleted_at is null) then
      update public.licences set membership_id = mid, invite_id = null,
          status = case when status = 'pending' and credit_months is not null then 'active' else status end,
          start_date = case when status = 'pending' and credit_months is not null then today else start_date end,
          expiry_date = case when status = 'pending' and credit_months is not null then (today + make_interval(months => credit_months))::date else expiry_date end,
          credit_months = null
        where invite_id = inv.id and deleted_at is null and status in ('active', 'pending');
    end if;
    update public.payments set membership_id = mid where invite_id = inv.id and membership_id is null;
    if inv.role = 'business_owner' then perform private.grant_owner_trial(mid); end if;
    update public.invites set claimed_at = now(), claimed_by = p_user_id where id = inv.id;
    claimed := claimed + 1; first_biz := coalesce(first_biz, inv.business_id);
    perform private.log_event('invite.claim', 'succeeded', null, inv.business_id, p_user_id, jsonb_build_object('ua', p_user_agent));
  end loop;
  return jsonb_build_object('ok', true, 'claimed', claimed, 'business_id', first_biz);
end $$;

-- 9. Payment API: the payment names the person (email); no email means the business owner.
--    Someone who has not signed in yet is paid for in advance against their invite.
drop function public.app_record_payment(uuid, uuid, bigint, text, text, numeric, text, date, integer, text, text, text, text, text);
create function public.app_record_payment(
  p_client uuid, p_business_id uuid, p_business_no bigint, p_provider text, p_external_id text, p_amount numeric,
  p_currency text, p_paid_on date, p_period_months int, p_method text, p_note text,
  p_ip text default null, p_request_id text default null, p_user_agent text default null, p_user_email text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  today date := (now() at time zone 'Asia/Kolkata')::date;
  prov text := lower(btrim(coalesce(p_provider, '')));
  ext text := btrim(coalesce(p_external_id, ''));
  em text := lower(btrim(coalesce(p_user_email, '')));
  curr text := upper(coalesce(nullif(btrim(p_currency), ''), 'INR'));
  paid date := coalesce(p_paid_on, (now() at time zone 'Asia/Kolkata')::date);
  b uuid; pay record; person uuid; mid uuid; iid uuid; cur_id uuid; cur_plan text; cur_exp date; cur_vu timestamptz; eff date;
  lid uuid; pid uuid; final_exp date; credited boolean := false;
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
  if em <> '' and em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    return private.pay_deny(p_client, null, 'invalid_request', 'user_email is not a valid email', p_ip, p_request_id, p_user_agent, jsonb_build_object('provider', prov, 'payment_id', ext));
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

  -- who is it for?
  if em = '' then
    select m.id into mid from public.memberships m join public.businesses bb on bb.id = m.business_id
     where m.business_id = b and m.user_id = bb.owner_id and m.role = 'business_owner' and m.deleted_at is null;
  else
    select id into person from public.users where lower(email) = em and deleted_at is null;
    if person is not null then
      select id into mid from public.memberships where user_id = person and business_id = b and deleted_at is null;
    end if;
    if mid is null then
      select id into iid from public.invites where business_id = b and lower(email) = em and deleted_at is null and claimed_at is null;
    end if;
  end if;
  if mid is null and iid is null then
    return private.pay_deny(p_client, b, 'not_found', 'That person is not in this business and has no open invite', p_ip, p_request_id, p_user_agent, jsonb_build_object('provider', prov, 'payment_id', ext));
  end if;

  perform private.set_context(null, 'service', 'payments_api', p_request_id, p_ip, 'Payment ' || prov || ' ' || ext || ' recorded', p_client::text);

  if mid is not null then
    select id, plan, expiry_date into cur_id, cur_plan, cur_exp
      from public.licences where membership_id = mid and status = 'active' and deleted_at is null for update;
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
      insert into public.licences (business_id, membership_id, plan, start_date, expiry_date, status)
        values (b, mid, 'paid', today,
                (case when cur_id is not null and now() < cur_vu then eff else today end + make_interval(months => p_period_months))::date, 'active')
        returning id into lid;
    end if;
    final_exp := (private.licence_valid_until(lid) at time zone 'Asia/Kolkata')::date - 1;
  else
    -- not signed in yet: extend what the app owner set up for the invite, otherwise keep prepaid credit that starts when they join
    select id, expiry_date into cur_id, cur_exp from public.licences where invite_id = iid and status = 'active' and deleted_at is null for update;
    if cur_id is not null then
      lid := cur_id;
      update public.licences set expiry_date = (cur_exp + make_interval(months => p_period_months))::date where id = lid;
    else
      select id into lid from public.licences where invite_id = iid and status = 'pending' and credit_months is not null and deleted_at is null for update;
      if lid is not null then
        update public.licences set credit_months = least(credit_months + p_period_months, 1200) where id = lid;
      else
        insert into public.licences (business_id, invite_id, plan, start_date, expiry_date, status, credit_months)
          values (b, iid, 'paid', today, today, 'pending', p_period_months) returning id into lid;
      end if;
      credited := true;
    end if;
  end if;

  insert into public.payments (business_id, paid_on, amount, status, kind, client_id, provider, external_id, method, currency, period_months, licence_id, membership_id, invite_id, note)
    values (b, paid, p_amount, 'paid', 'payment', p_client, prov, ext, nullif(btrim(p_method), ''), curr, p_period_months, lid, mid, iid, nullif(left(btrim(coalesce(p_note, '')), 500), ''))
    returning id into pid;

  perform public.app_log_event('payment.record', 'succeeded', null, b, null, null, p_ip, p_user_agent, p_request_id,
    jsonb_build_object('payment_id', pid, 'licence_id', lid, 'licence_expiry_date', final_exp, 'credited_until_signin', credited), p_client::text);
  return jsonb_build_object('ok', true, 'duplicate', false, 'payment_id', pid, 'licence_id', lid, 'plan', 'paid',
    'licence_expiry_date', final_exp, 'credited_until_signin', credited);
end $$;

-- 10. Existing users (not owners) get one free paid month so nobody is cut off the day this goes live
select private.set_context(null, 'system', 'migration', null, null, 'Free one-month paid licence for existing users (migration P)');
insert into public.licences (business_id, membership_id, plan, start_date, expiry_date, status)
select m.business_id, m.id, 'paid', (now() at time zone 'Asia/Kolkata')::date,
       ((now() at time zone 'Asia/Kolkata')::date + interval '1 month')::date, 'active'
  from public.memberships m
 where m.role = 'user' and m.deleted_at is null;

select private.lock_api_functions();
