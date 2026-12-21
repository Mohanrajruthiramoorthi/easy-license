-- Migration Q: a user (not an owner) can only join once the owner has paid for them.
-- An invite with no paid licence or prepaid credit is not claimed (code licence_required); owners are never refused.
create function private.invite_is_paid(p_invite uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.licences li
   where li.invite_id = p_invite and li.deleted_at is null and li.plan = 'paid'
     and ((li.status = 'pending' and coalesce(li.credit_months, 0) > 0)
       or (li.status = 'active' and li.expiry_date >= (now() at time zone 'Asia/Kolkata')::date))) $$;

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
  -- only owners, and users whose licence the owner has paid for, may join
  select * into inv from public.invites
   where lower(email) = em and deleted_at is null and claimed_at is null and (role = 'business_owner' or private.invite_is_paid(id))
   order by created_at limit 1;
  if not found then
    perform private.log_event('invite.claim', 'blocked', 'licence_required', null, p_user_id, null);
    return jsonb_build_object('ok', false, 'code', 'licence_required',
      'message', 'Your business owner has not paid for your licence yet. Ask them to activate it, then sign in again.');
  end if;
  if u.id is null then
    insert into public.users (id, name, email, phone, role, status)
    values (p_user_id, coalesce(nullif(btrim(inv.name), ''), nullif(btrim(p_name), ''), split_part(em, '@', 1)), em, coalesce(inv.phone, p_phone), 'user', 'active');
  end if;
  for inv in select * from public.invites where lower(email) = em and deleted_at is null and claimed_at is null
              and (role = 'business_owner' or private.invite_is_paid(id)) order by created_at loop
    select id into mid from public.memberships where user_id = p_user_id and business_id = inv.business_id and deleted_at is null;
    if mid is null then
      insert into public.memberships (user_id, business_id, role) values (p_user_id, inv.business_id, inv.role) returning id into mid;
      if inv.role = 'business_owner' then
        update public.businesses set owner_id = p_user_id where id = inv.business_id and owner_id is null;
      end if;
    end if;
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
select private.lock_api_functions();
