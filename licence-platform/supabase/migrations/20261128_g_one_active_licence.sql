-- Migration G: a business has at most ONE active licence.
-- Creating a new licence supersedes (soft-revokes, audited) the business's current active one.

-- 1. Clean existing data: keep the newest active licence per business, revoke the rest (audited, nothing deleted).
do $$
declare r record;
begin
  perform private.set_context(null, 'system', 'migration', null, null, 'Superseded: one active licence per business (migration G)');
  for r in
    select id from (
      select id, row_number() over (partition by business_id order by created_at desc, id desc) rn
        from public.licences where deleted_at is null and status = 'active') x
     where rn > 1
  loop
    update public.licences set status = 'revoked' where id = r.id;
  end loop;
end $$;

-- 2. Enforce it in the database.
create unique index licences_one_active_per_business
  on public.licences (business_id) where status = 'active' and deleted_at is null;

-- 3. cmd_create_licence supersedes the current active licence instead of failing.
create or replace function public.cmd_create_licence(p_business uuid, p_plan text, p_start date, p_expiry date, p_reason text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare lid uuid; old_id uuid;
begin
  perform private.require_admin();
  if p_plan not in ('trial','paid') then raise exception 'Plan must be trial or paid'; end if;
  if p_start is null or p_expiry is null or p_expiry < p_start then raise exception 'Expiry must be on or after start'; end if;
  if not exists (select 1 from public.businesses where id = p_business and deleted_at is null) then raise exception 'Business not found'; end if;
  if p_plan = 'trial' and exists (select 1 from public.licences where business_id = p_business and plan = 'trial' and deleted_at is null) then
    raise exception 'This business already has a trial licence';
  end if;
  perform private.begin_command(coalesce(nullif(btrim(p_reason), ''), 'Licence created by app owner'));
  select id into old_id from public.licences where business_id = p_business and status = 'active' and deleted_at is null for update;
  if old_id is not null then
    perform private.begin_command('Superseded by a new ' || p_plan || ' licence');
    update public.licences set status = 'revoked' where id = old_id;
    perform private.begin_command(coalesce(nullif(btrim(p_reason), ''), 'Licence created by app owner'));
  end if;
  insert into public.licences (business_id, plan, start_date, expiry_date, status) values (p_business, p_plan, p_start, p_expiry, 'active') returning id into lid;
  return jsonb_build_object('ok', true, 'licence_id', lid, 'superseded', old_id);
end $$;

-- 4. Re-lock the API surface after changing a function.
select private.lock_api_functions();
