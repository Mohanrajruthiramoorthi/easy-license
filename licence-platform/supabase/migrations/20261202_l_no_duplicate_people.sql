-- Migration L: one person appears once per business.
-- Found 2 Dec 2026: a cancelled invite was restored for someone who was already a member of that business
-- (kalaimay231997@gmail.com in Vaagai finance), so the same email showed twice. Creating invites already refused
-- duplicates; restoring did not. Restore now refuses:
--   invite     → if it was already accepted, the email already has an open invite there, or that person already
--                belongs to the business (or their account is deleted)
--   membership → if the person already has a live membership in that business
-- Enrolling an email whose account is deleted is refused too (the invite could never be accepted).

create or replace function public.cmd_restore(p_entity text, p_id uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare t text := private.entity_table(p_entity); r text := private.need_reason(p_reason); n int; inv record; mem record;
begin
  perform private.require_admin();
  if t is null then raise exception 'Unknown entity %', p_entity; end if;

  if p_entity = 'invite' then
    select id, business_id, lower(email) as email, claimed_at, deleted_at into inv from public.invites where id = p_id;
    if inv.id is not null and inv.deleted_at is not null then
      if inv.claimed_at is not null then
        raise exception 'This invite was already accepted. Nothing to restore.';
      end if;
      if exists (select 1 from public.invites where business_id = inv.business_id and lower(email) = inv.email
                  and deleted_at is null and claimed_at is null and id <> inv.id) then
        raise exception 'That email already has an open invite to this business.';
      end if;
      if exists (select 1 from public.users u join public.memberships m on m.user_id = u.id
                  where lower(u.email) = inv.email and m.business_id = inv.business_id and m.deleted_at is null) then
        raise exception 'That person already belongs to this business.';
      end if;
      if exists (select 1 from public.users where lower(email) = inv.email and deleted_at is not null) then
        raise exception 'That person''s account is deleted. Restore the account first.';
      end if;
    end if;
  elsif p_entity = 'membership' then
    select id, user_id, business_id, deleted_at into mem from public.memberships where id = p_id;
    if mem.id is not null and mem.deleted_at is not null and exists (
         select 1 from public.memberships where user_id = mem.user_id and business_id = mem.business_id and deleted_at is null) then
      raise exception 'That person already belongs to this business.';
    end if;
  end if;

  perform private.begin_command(r);
  execute format('update public.%I set deleted_at = null, deleted_by = null, delete_reason = null where id = $1 and deleted_at is not null', t) using p_id;
  get diagnostics n = row_count;
  if n = 0 then raise exception 'Nothing to restore'; end if;
  return jsonb_build_object('ok', true);
end $$;

-- Enrolment: same as migration F, plus refusing an email whose account is deleted.
create or replace function public.app_create_invite(p_actor uuid, p_business_id uuid, p_email text, p_name text default null, p_phone text default null,
  p_role text default 'user', p_ip text default null, p_request_id text default null, p_user_agent text default null, p_client_id text default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare a record; em text := lower(btrim(coalesce(p_email, ''))); st jsonb; iid uuid; eu uuid; mid uuid; is_owner boolean;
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
  if eu is not null then
    if exists (select 1 from public.memberships where user_id = eu and business_id = p_business_id and deleted_at is null) then
      perform private.log_event('enrol.attempt', 'blocked', 'already_member', p_business_id, p_actor, null);
      return jsonb_build_object('ok', false, 'code', 'already_member', 'message', 'That person already belongs to this business.');
    end if;
    insert into public.memberships (user_id, business_id, role) values (eu, p_business_id, p_role) returning id into mid;
    if p_role = 'business_owner' then
      update public.businesses set owner_id = eu where id = p_business_id and owner_id is null;
    end if;
    perform private.log_event('enrol.member_added', 'succeeded', null, p_business_id, p_actor, jsonb_build_object('membership_id', mid, 'user_id', eu));
    return jsonb_build_object('ok', true, 'member_added', true, 'membership_id', mid);
  end if;
  if exists (select 1 from public.invites where business_id = p_business_id and lower(email) = em and deleted_at is null and claimed_at is null) then
    perform private.log_event('enrol.attempt', 'blocked', 'already_invited', p_business_id, p_actor, null);
    return jsonb_build_object('ok', false, 'code', 'already_invited', 'message', 'That email already has an open invite to this business.');
  end if;
  insert into public.invites (business_id, email, name, phone, role) values (p_business_id, em, nullif(btrim(p_name), ''), nullif(btrim(p_phone), ''), p_role) returning id into iid;
  perform private.log_event('enrol.created', 'succeeded', null, p_business_id, p_actor, jsonb_build_object('invite_id', iid));
  return jsonb_build_object('ok', true, 'invite_id', iid);
end $$;

select private.lock_api_functions();
