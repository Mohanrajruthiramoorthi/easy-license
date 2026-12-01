-- Edition tests (migration K). Run via execute_sql; everything is rolled back (the DO block ends by raising).
-- Success is reported as: EDITION TESTS PASSED (n checks)
create or replace function pg_temp.as_user(p_uid uuid, p_sql text) returns text language plpgsql as $f$
declare msg text;
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  set local role authenticated;
  begin execute p_sql; msg := null; exception when others then msg := sqlerrm; end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return msg;
end $f$;

do $t$
declare
  admin_id uuid; owner_id uuid; n int := 0; r text; st jsonb; ba uuid; bb uuid; ed text;
begin
  select id into admin_id from public.users where role = 'super_admin' and deleted_at is null limit 1;
  assert admin_id is not null, 'need a super_admin'; n := n + 1;

  -- 1. existing businesses default to offline; bad values are refused
  assert not exists (select 1 from public.businesses where edition is null), 'edition is never null'; n := n + 1;
  begin
    update public.businesses set edition = 'cloud' where id = (select id from public.businesses limit 1);
    assert false, 'bad edition accepted';
  exception when check_violation then n := n + 1; end;

  -- 2. app owner creates businesses with an edition (default offline)
  perform set_config('request.jwt.claims', json_build_object('sub', admin_id, 'role', 'authenticated')::text, true);
  st := public.cmd_create_business('Edition Test Online', 'edition.owner@example.com', 'Ed Owner', null, '{"edition":"online"}');
  ba := (st->>'business_id')::uuid;
  st := public.cmd_create_business('Edition Test Default', 'edition.owner2@example.com', 'Ed Owner 2', null, '{}');
  bb := (st->>'business_id')::uuid;
  perform set_config('request.jwt.claims', '', true);
  assert (select edition from public.businesses where id = ba) = 'online', 'created as online'; n := n + 1;
  assert (select edition from public.businesses where id = bb) = 'offline', 'default offline'; n := n + 1;

  -- 3. only the app owner changes the edition
  r := pg_temp.as_user(admin_id, format($$select public.cmd_update_business(%L, '{"edition":"both"}')$$, bb));
  assert r is null and (select edition from public.businesses where id = bb) = 'both', 'admin can change edition: '||coalesce(r,''); n := n + 1;
  r := pg_temp.as_user(admin_id, format($$select public.cmd_update_business(%L, '{"edition":"cloud"}')$$, bb));
  assert r like 'Edition must be%', 'bad edition refused: '||coalesce(r,'allowed'); n := n + 1;
  select m.user_id into owner_id from public.memberships m where m.role = 'business_owner' and m.deleted_at is null
    and exists (select 1 from public.users u where u.id = m.user_id and u.role = 'user') limit 1;
  if owner_id is not null then
    r := pg_temp.as_user(owner_id, format($$select public.cmd_update_business(%L, '{"edition":"online"}')$$,
      (select business_id from public.memberships where user_id = owner_id and role = 'business_owner' and deleted_at is null limit 1)));
    assert r is not null, 'business owner must not change the edition'; n := n + 1;
  end if;

  -- 4. self-registration records the edition and rejects bad values
  st := public.app_register_business(admin_id, 'Admin Person', 'admin@example.com', '+919840011223', 'Edition Self Reg', 14, null, null, null, null, 'online');
  if (st->>'ok')::boolean then
    assert st->>'edition' = 'online' and (select edition from public.businesses where id = (st->>'business_id')::uuid) = 'online', 'registered online'; n := n + 1;
  end if;
  st := public.app_register_business(admin_id, 'Admin Person', 'admin@example.com', '+919840011223', 'Edition Bad', 14, null, null, null, null, 'cloud');
  assert st->>'code' = 'invalid_input', 'bad edition on register refused'; n := n + 1;
  st := public.app_register_business(admin_id, 'Admin Person', 'admin@example.com', '+919840011223', 'Edition Default Reg', 14);
  if (st->>'ok')::boolean then
    assert (select edition from public.businesses where id = (st->>'business_id')::uuid) = 'offline', 'old callers get offline'; n := n + 1;
  end if;

  -- 5. my_context returns the edition for each business
  if owner_id is not null then
    perform set_config('request.jwt.claims', json_build_object('sub', owner_id, 'role', 'authenticated')::text, true);
    st := public.my_context();
    perform set_config('request.jwt.claims', '', true);
    assert jsonb_array_length(st->'memberships') > 0, 'owner has memberships'; n := n + 1;
    select e->'business'->>'edition' into ed from jsonb_array_elements(st->'memberships') e limit 1;
    assert ed in ('offline', 'online', 'both'), 'my_context includes edition: '||coalesce(ed,'missing'); n := n + 1;
  end if;

  raise exception 'EDITION TESTS PASSED (% checks)', n;
end $t$;
