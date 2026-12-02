-- Self-registration tests (migrations M, N). Run via execute_sql; everything is rolled back (the DO block ends by raising).
-- Success is reported as: REGISTER TESTS PASSED (n checks)
do $t$
declare n int := 0; st jsonb; newbie uuid := gen_random_uuid(); bid uuid;
begin
  -- 1. a brand-new person (Google login, no profile yet) registers a business
  insert into auth.users (id, email, aud, role) values (newbie, 'reg.newbie@example.com', 'authenticated', 'authenticated');
  st := public.app_register_business(newbie, 'Reg Newbie', 'Reg.Newbie@example.com', '9840011223', 'Newbie Finance', 14, null, null, null, null, 'online');
  assert (st->>'ok')::boolean, 'new person registers: '||st::text; n := n + 1;
  bid := (st->>'business_id')::uuid;
  assert exists (select 1 from public.users where id = newbie and email = 'reg.newbie@example.com' and role = 'user' and status = 'active' and deleted_at is null), 'profile created'; n := n + 1;
  assert exists (select 1 from public.memberships where user_id = newbie and business_id = bid and role = 'business_owner' and deleted_at is null), 'owner membership'; n := n + 1;
  assert (select owner_id = newbie and edition = 'online' from public.businesses where id = bid), 'business owner + edition'; n := n + 1;
  assert exists (select 1 from public.licences where business_id = bid and plan = 'trial' and status = 'active'), 'trial licence'; n := n + 1;
  assert exists (select 1 from public.event_log where event = 'register.succeeded' and user_id = newbie), 'logged'; n := n + 1;

  -- 2. the same person registers a second business: profile reused, not duplicated
  st := public.app_register_business(newbie, 'Reg Newbie', 'reg.newbie@example.com', '9840011223', 'Newbie Finance Two', 14);
  assert (st->>'ok')::boolean, 'second business: '||st::text; n := n + 1;
  assert (select count(*) from public.users where id = newbie) = 1, 'one profile'; n := n + 1;
  assert (select count(*) from public.memberships where user_id = newbie and role = 'business_owner' and deleted_at is null) = 2, 'two owned'; n := n + 1;

  -- 3. no cap: a fourth and fifth business are allowed (migration N); a deleted account is still refused
  st := public.app_register_business(newbie, 'Reg Newbie', 'reg.newbie@example.com', null, 'Newbie Three', 14);
  assert (st->>'ok')::boolean, 'third: '||st::text;
  st := public.app_register_business(newbie, 'Reg Newbie', 'reg.newbie@example.com', null, 'Newbie Four', 14);
  assert (st->>'ok')::boolean, 'fourth: '||st::text; n := n + 1;
  st := public.app_register_business(newbie, 'Reg Newbie', 'reg.newbie@example.com', null, 'Newbie Five', 14);
  assert (st->>'ok')::boolean, 'fifth: '||st::text;
  assert (select count(*) from public.memberships where user_id = newbie and role = 'business_owner' and deleted_at is null) = 5, 'five owned'; n := n + 1;
  update public.users set deleted_at = now(), deleted_by = newbie, delete_reason = 'removed in test' where id = newbie;
  st := public.app_register_business(newbie, 'Reg Newbie', 'reg.newbie@example.com', null, 'Newbie Six', 14);
  assert st->>'code' = 'account_deactivated', 'deleted account: '||st::text; n := n + 1;

  raise exception 'REGISTER TESTS PASSED (% checks)', n;
end $t$;
