-- No-duplicate tests (migration L). Run via execute_sql; everything is rolled back (the DO block ends by raising).
-- Success is reported as: DUPLICATE TESTS PASSED (n checks)
do $t$
declare
  admin_id uuid; n int := 0; st jsonb; biz uuid; biz2 uuid; person uuid := gen_random_uuid(); gone uuid := gen_random_uuid();
  inv_old uuid; inv_open uuid; inv_claimed uuid; mem_old uuid; msg text;
begin
  select id into admin_id from public.users where role = 'super_admin' and deleted_at is null limit 1;
  assert admin_id is not null, 'need a super_admin'; n := n + 1;
  perform set_config('request.jwt.claims', json_build_object('sub', admin_id, 'role', 'authenticated')::text, true);

  st := public.cmd_create_business('Dup Test A', 'dup.owner@example.com', 'Dup Owner', null, '{}');
  biz := (st->>'business_id')::uuid;
  st := public.cmd_create_business('Dup Test B', 'dup.owner2@example.com', 'Dup Owner 2', null, '{}');
  biz2 := (st->>'business_id')::uuid;
  assert biz is not null and biz2 is not null, 'test businesses: '||st::text; n := n + 1;

  -- a person who is already a member of A, with an old cancelled invite to A
  insert into auth.users (id, email, aud, role) values (person, 'dup.person@example.com', 'authenticated', 'authenticated');
  insert into public.users (id, name, email, role, status) values (person, 'Dup Person', 'dup.person@example.com', 'user', 'active');
  insert into public.memberships (user_id, business_id, role) values (person, biz, 'user');
  insert into public.invites (business_id, email, name, role, deleted_at, deleted_by, delete_reason)
    values (biz, 'dup.person@example.com', 'Dup Person', 'user', now(), admin_id, 'cancelled') returning id into inv_old;

  -- 1. restoring the cancelled invite of an existing member is refused
  begin perform public.cmd_restore('invite', inv_old, 'test'); msg := null; exception when others then msg := sqlerrm; end;
  assert msg like '%already belongs%', 'restore invite of a member: '||coalesce(msg, 'allowed'); n := n + 1;

  -- 2. restoring an invite that was already accepted is refused
  insert into public.invites (business_id, email, name, role, claimed_at, claimed_by, deleted_at, deleted_by, delete_reason)
    values (biz2, 'dup.person@example.com', 'Dup Person', 'user', now(), person, now(), admin_id, 'removed in test') returning id into inv_claimed;
  begin perform public.cmd_restore('invite', inv_claimed, 'test'); msg := null; exception when others then msg := sqlerrm; end;
  assert msg like '%already accepted%', 'restore accepted invite: '||coalesce(msg, 'allowed'); n := n + 1;

  -- 3. restoring a cancelled invite when the email already has an open one is refused
  insert into public.invites (business_id, email, name, role) values (biz2, 'new.person@example.com', 'New', 'user') returning id into inv_open;
  insert into public.invites (business_id, email, name, role, deleted_at, deleted_by, delete_reason)
    values (biz2, 'new.person@example.com', 'New', 'user', now(), admin_id, 'removed in test') returning id into inv_old;
  begin perform public.cmd_restore('invite', inv_old, 'test'); msg := null; exception when others then msg := sqlerrm; end;
  assert msg like '%open invite%', 'restore second open invite: '||coalesce(msg, 'allowed'); n := n + 1;

  -- 4. a plain cancelled invite (no member, no open invite) still restores
  update public.invites set deleted_at = now(), deleted_by = admin_id, delete_reason = 'removed in test' where id = inv_open;
  perform public.cmd_restore('invite', inv_old, 'test');
  assert (select deleted_at is null from public.invites where id = inv_old), 'normal invite restore'; n := n + 1;

  -- 5. restoring a removed membership while a live one exists is refused
  insert into public.memberships (user_id, business_id, role, deleted_at, deleted_by, delete_reason)
    values (person, biz2, 'user', now(), admin_id, 'removed in test') returning id into mem_old;
  insert into public.memberships (user_id, business_id, role) values (person, biz2, 'user');
  begin perform public.cmd_restore('membership', mem_old, 'test'); msg := null; exception when others then msg := sqlerrm; end;
  assert msg like '%already belongs%', 'restore duplicate membership: '||coalesce(msg, 'allowed'); n := n + 1;

  -- 6. enrolling: existing member refused; deleted account refused (and logged)
  st := public.app_create_invite(admin_id, biz, 'Dup.Person@example.com', 'Dup', null, 'user');
  assert st->>'code' = 'already_member', 'enrol member: '||st::text; n := n + 1;
  insert into auth.users (id, email, aud, role) values (gone, 'gone.person@example.com', 'authenticated', 'authenticated');
  insert into public.users (id, name, email, role, status, deleted_at, deleted_by, delete_reason)
    values (gone, 'Gone', 'gone.person@example.com', 'user', 'active', now(), admin_id, 'removed in test');
  st := public.app_create_invite(admin_id, biz, 'gone.person@example.com', 'Gone', null, 'user');
  assert st->>'code' = 'account_deleted', 'enrol deleted account: '||st::text; n := n + 1;
  assert exists (select 1 from public.event_log where event = 'enrol.attempt' and reason = 'account_deleted' and business_id = biz), 'denial logged'; n := n + 1;
  -- restoring an invite for a deleted account is refused
  insert into public.invites (business_id, email, name, role, deleted_at, deleted_by, delete_reason)
    values (biz2, 'gone.person@example.com', 'Gone', 'user', now(), admin_id, 'removed in test') returning id into inv_old;
  begin perform public.cmd_restore('invite', inv_old, 'test'); msg := null; exception when others then msg := sqlerrm; end;
  assert msg like '%account is deleted%', 'restore invite of deleted account: '||coalesce(msg, 'allowed'); n := n + 1;

  -- 7. second open invite through enrolment is still refused
  st := public.app_create_invite(admin_id, biz, 'fresh.person@example.com', 'Fresh', null, 'user');
  assert (st->>'ok')::boolean, 'first invite: '||st::text;
  st := public.app_create_invite(admin_id, biz, 'FRESH.person@example.com', 'Fresh', null, 'user');
  assert st->>'code' = 'already_invited', 'second invite: '||st::text; n := n + 1;

  raise exception 'DUPLICATE TESTS PASSED (% checks)', n;
end $t$;
