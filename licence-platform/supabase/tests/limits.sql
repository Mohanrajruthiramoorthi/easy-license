-- Configurable limits tests (migration O). Run via execute_sql; everything is rolled back (the DO block ends by raising).
-- Success is reported as: LIMIT TESTS PASSED (n checks)
do $t$
declare
  admin_id uuid; n int := 0; st jsonb; msg text; p uuid := gen_random_uuid(); owner uuid := gen_random_uuid();
  biz uuid; i int; lic_days int;
begin
  select id into admin_id from public.users where role = 'super_admin' and deleted_at is null limit 1;
  assert admin_id is not null, 'need a super_admin'; n := n + 1;

  -- 1. defaults: no business cap, no staff cap, 14 trial days, 5 attempts/hour
  assert (select max_businesses_per_person is null and max_staff_per_business is null and trial_days = 14 and register_attempts_per_hour = 5
            from public.platform_settings), 'defaults'; n := n + 1;
  assert (select count(*) from public.platform_settings) = 1, 'one settings row'; n := n + 1;

  -- 2. only the app owner changes settings; bad values refused; changes audited
  perform set_config('request.jwt.claims', json_build_object('sub', owner, 'role', 'authenticated')::text, true);
  begin perform public.cmd_update_platform_settings('{"trial_days": 30}', 'test change'); msg := null; exception when others then msg := sqlerrm; end;
  assert msg like '%app owner%', 'non-admin refused: '||coalesce(msg, 'allowed'); n := n + 1;
  perform set_config('request.jwt.claims', json_build_object('sub', admin_id, 'role', 'authenticated')::text, true);
  begin perform public.cmd_update_platform_settings('{"trial_days": 0}', 'test change'); msg := null; exception when others then msg := sqlerrm; end;
  assert msg is not null, 'trial 0 refused'; n := n + 1;
  begin perform public.cmd_update_platform_settings('{"max_staff_per_business": -2}', 'test change'); msg := null; exception when others then msg := sqlerrm; end;
  assert msg is not null, 'negative refused'; n := n + 1;
  begin perform public.cmd_update_platform_settings('{"anything": 1}', 'test change'); msg := null; exception when others then msg := sqlerrm; end;
  assert msg like '%cannot be changed%', 'unknown key refused'; n := n + 1;
  perform public.cmd_update_platform_settings('{"max_businesses_per_person": 2, "max_staff_per_business": 2, "trial_days": 30, "register_attempts_per_hour": 3}', 'test change');
  assert exists (select 1 from public.audit_log where table_name = 'platform_settings' and action = 'update' and reason = 'test change'), 'audited'; n := n + 1;

  -- 3. business cap: 2 for everyone; person override 3; 0 = unlimited; trial from settings
  insert into auth.users (id, email, aud, role) values (p, 'limit.person@example.com', 'authenticated', 'authenticated');
  st := public.app_register_business(p, 'Limit Person', 'limit.person@example.com', null, 'Limit One', 14, null, null, null, null, 'online');
  assert (st->>'ok')::boolean and (st->>'trial_days')::int = 30, 'first + 30-day trial: '||st::text; n := n + 1;
  select expiry_date - start_date into lic_days from public.licences where business_id = (st->>'business_id')::uuid;
  assert lic_days = 30, 'licence is 30 days: '||lic_days; n := n + 1;
  st := public.app_register_business(p, 'Limit Person', 'limit.person@example.com', null, 'Limit Two', 14);
  assert (st->>'ok')::boolean, 'second';
  st := public.app_register_business(p, 'Limit Person', 'limit.person@example.com', null, 'Limit Three', 14);
  assert st->>'code' = 'too_many_businesses' and st->>'message' like '%up to 2%', 'cap 2: '||st::text; n := n + 1;
  perform public.cmd_set_person_limit(p, 3, 'test override');
  st := public.app_register_business(p, 'Limit Person', 'limit.person@example.com', null, 'Limit Three', 14);
  assert (st->>'ok')::boolean, 'override 3 allows third: '||st::text; n := n + 1;
  st := public.app_register_business(p, 'Limit Person', 'limit.person@example.com', null, 'Limit Four', 14);
  assert st->>'code' = 'too_many_businesses', 'override 3 stops fourth'; n := n + 1;
  perform public.cmd_set_person_limit(p, 0, 'test unlimited');
  st := public.app_register_business(p, 'Limit Person', 'limit.person@example.com', null, 'Limit Four', 14);
  assert (st->>'ok')::boolean, '0 = unlimited: '||st::text; n := n + 1;
  perform public.cmd_set_person_limit(p, null, 'test back to default');
  assert (select max_businesses is null from public.users where id = p), 'back to default'; n := n + 1;

  -- 4. staff cap: 2 for everyone; business override; owners not counted; app owner not held to it
  biz := (select business_id from public.memberships where user_id = p and role = 'business_owner' and deleted_at is null limit 1);
  st := public.app_create_invite(p, biz, 'staff1@example.com', 'S1', null, 'user'); assert (st->>'ok')::boolean, 's1 '||st::text;
  st := public.app_create_invite(p, biz, 'staff2@example.com', 'S2', null, 'user'); assert (st->>'ok')::boolean, 's2 '||st::text;
  st := public.app_create_invite(p, biz, 'staff3@example.com', 'S3', null, 'user');
  assert st->>'code' = 'staff_limit' and st->>'message' like '%up to 2%', 'staff cap 2: '||st::text; n := n + 1;
  assert exists (select 1 from public.event_log where event = 'enrol.attempt' and reason = 'staff_limit' and business_id = biz), 'staff denial logged'; n := n + 1;
  st := public.app_create_invite(admin_id, biz, 'staff3@example.com', 'S3', null, 'user');
  assert (st->>'ok')::boolean, 'app owner not held to the cap: '||st::text; n := n + 1;
  perform public.cmd_update_business(biz, '{"max_staff": 5}');
  st := public.app_create_invite(p, biz, 'staff4@example.com', 'S4', null, 'user');
  assert (st->>'ok')::boolean, 'business override 5: '||st::text; n := n + 1;
  perform public.cmd_update_business(biz, '{"max_staff": 0}');
  for i in 5..8 loop st := public.app_create_invite(p, biz, 'staff'||i||'@example.com', 'S', null, 'user'); end loop;
  assert (st->>'ok')::boolean, 'business 0 = unlimited: '||st::text; n := n + 1;
  -- owner cannot change the staff limit themselves
  perform set_config('request.jwt.claims', json_build_object('sub', p, 'role', 'authenticated')::text, true);
  begin perform public.cmd_update_business(biz, '{"max_staff": 99}'); msg := null; exception when others then msg := sqlerrm; end;
  assert msg like '%app owner%', 'owner cannot raise own limit: '||coalesce(msg, 'allowed'); n := n + 1;

  -- 5. attempts per hour come from the settings; empty = no limit
  perform set_config('request.jwt.claims', json_build_object('sub', admin_id, 'role', 'authenticated')::text, true);
  for i in 1..3 loop st := public.app_rate_limit('register', 'test-ip-1', 5, 60); end loop;
  st := public.app_rate_limit('register', 'test-ip-1', 5, 60);
  assert st->>'code' = 'rate_limited', '3 per hour from settings: '||st::text; n := n + 1;
  perform public.cmd_update_platform_settings('{"register_attempts_per_hour": null}', 'test no limit');
  st := public.app_rate_limit('register', 'test-ip-1', 5, 60);
  assert (st->>'ok')::boolean, 'no limit: '||st::text; n := n + 1;

  raise exception 'LIMIT TESTS PASSED (% checks)', n;
end $t$;
