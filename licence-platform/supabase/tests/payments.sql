-- Payments API tests. Run via execute_sql; everything is rolled back (the DO block ends by raising).
-- Success is reported as: PAYMENT TESTS PASSED (n checks)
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
  admin_id uuid; n int := 0; r text; st jsonb; key text; cid uuid; today date := (now() at time zone 'Asia/Kolkata')::date;
  ba uuid; bb uuid; bc uuid; oma uuid; omb uuid; omc uuid; uam uuid; nid uuid; bno bigint; lid uuid; lid2 uuid; pid uuid; expd date; hash text; cnt int;
begin
  select id into admin_id from public.users where role = 'super_admin' and deleted_at is null limit 1;
  assert admin_id is not null, 'need a super_admin'; n := n + 1;

  -- 1. API client creation: key shown once, only a hash stored, hash masked in audit
  r := pg_temp.as_user(gen_random_uuid(), $$select public.cmd_create_api_client('Nope')$$);
  assert r is not null, 'non-admin must not create clients'; n := n + 1;
  perform set_config('request.jwt.claims', json_build_object('sub', admin_id, 'role', 'authenticated')::text, true);
  st := public.cmd_create_api_client('Test billing app');
  perform set_config('request.jwt.claims', '', true);
  key := st->>'api_key'; cid := (st->>'client_id')::uuid;
  assert key like 'ld_%' and char_length(key) = 67, 'key format: '||coalesce(key,'null'); n := n + 1;
  hash := encode(sha256(convert_to(key, 'utf8')), 'hex');
  assert (select key_hash = hash and key_hash <> key and key_prefix = left(key, 9) from public.api_clients where id = cid), 'only the hash is stored'; n := n + 1;
  assert (select count(*) from public.audit_log where table_name = 'api_clients' and row_id = cid and new_row->>'key_hash' like '%***') = 1, 'key hash masked in audit'; n := n + 1;
  r := pg_temp.as_user(admin_id, $$select key_hash from public.api_clients$$);
  assert r like 'permission denied%', 'key_hash column is not readable by app users: '||coalesce(r,'allowed'); n := n + 1;
  r := pg_temp.as_user(admin_id, $$select name, key_prefix, status from public.api_clients$$);
  assert r is null, 'admin can list clients: '||coalesce(r,''); n := n + 1;

  -- 2. key check
  assert (public.app_authenticate_client(hash, 'ip-good')->>'ok')::boolean, 'valid key accepted'; n := n + 1;
  st := public.app_authenticate_client(encode(sha256(convert_to('ld_wrong', 'utf8')), 'hex'), 'ip-good');
  assert st->>'code' = 'unauthorized', 'wrong key refused'; n := n + 1;
  assert (select count(*) from public.event_log where event = 'payment.auth' and reason = 'bad_key') >= 1, 'bad key attempt logged'; n := n + 1;
  r := pg_temp.as_user(admin_id, format($$select public.app_record_payment(%L, null, 1, 'x', 'y', 1, null, null, 1, null, null)$$, cid));
  assert r like 'permission denied%', 'app_record_payment is not callable by users: '||coalesce(r,'allowed'); n := n + 1;

  -- fixtures: three businesses
  perform set_config('request.jwt.claims', json_build_object('sub', admin_id, 'role', 'authenticated')::text, true);
  perform public.cmd_create_business('Pay Test A', 'paya@example.com', 'A');
  perform public.cmd_create_business('Pay Test B', 'payb@example.com', 'B');
  perform public.cmd_create_business('Pay Test C', 'payc@example.com', 'C');
  perform set_config('request.jwt.claims', '', true);
  select id, business_no into ba, bno from public.businesses where name = 'Pay Test A';
  select id into bb from public.businesses where name = 'Pay Test B';
  select id into bc from public.businesses where name = 'Pay Test C';
  -- each business has a signed-in owner (a licence belongs to the owner's membership)
  for i in 1..3 loop
    nid := gen_random_uuid();
    insert into auth.users (id, email, aud, role) values (nid, 'payowner'||i||'@example.com', 'authenticated', 'authenticated');
    insert into public.users (id, name, email, role) values (nid, 'Owner '||i, 'payowner'||i||'@example.com', 'user');
    insert into public.memberships (user_id, business_id, role) values (nid, case i when 1 then ba when 2 then bb else bc end, 'business_owner');
    update public.businesses set owner_id = nid where id = case i when 1 then ba when 2 then bb else bc end;
  end loop;
  select id into oma from public.memberships where business_id = ba and role = 'business_owner';
  select id into omb from public.memberships where business_id = bb and role = 'business_owner';
  select id into omc from public.memberships where business_id = bc and role = 'business_owner';

  -- 3. no licence -> paid licence starting today
  st := public.app_record_payment(cid, ba, null, 'Razorpay', 'pay_001', 1200, null, null, 3, 'upi', 'first', 'ip-good', 'req-1');
  assert (st->>'ok')::boolean and not (st->>'duplicate')::boolean, 'payment recorded: '||st; n := n + 1;
  lid := (st->>'licence_id')::uuid; pid := (st->>'payment_id')::uuid;
  assert (select plan = 'paid' and status = 'active' and start_date = today and expiry_date = (today + make_interval(months => 3))::date from public.licences where id = lid), 'new paid licence: today + 3 months'; n := n + 1;
  assert (select provider = 'razorpay' and external_id = 'pay_001' and client_id = cid and licence_id = lid and currency = 'INR' and kind = 'payment' and status = 'paid' from public.payments where id = pid), 'payment row complete'; n := n + 1;

  -- 4. same payment id again: harmless repeat. Different details: conflict.
  st := public.app_record_payment(cid, ba, null, 'RAZORPAY', 'pay_001', 1200, null, null, 3, 'upi', null);
  assert (st->>'ok')::boolean and (st->>'duplicate')::boolean and (st->>'payment_id')::uuid = pid, 'duplicate returns the original: '||st; n := n + 1;
  assert (select count(*) from public.payments where provider = 'razorpay' and external_id = 'pay_001') = 1, 'no second row'; n := n + 1;
  st := public.app_record_payment(cid, ba, null, 'razorpay', 'pay_001', 999, null, null, 3, 'upi', null);
  assert st->>'code' = 'conflict', 'same id different amount is a conflict: '||st; n := n + 1;
  assert (select expiry_date from public.licences where id = lid) = (today + make_interval(months => 3))::date, 'repeat does not extend again'; n := n + 1;

  -- 5. running paid licence: stacks after the current expiry (addressed by business number this time)
  st := public.app_record_payment(cid, null, bno, 'razorpay', 'pay_002', 4000, 'inr', null, 12, 'card', null);
  assert (st->>'ok')::boolean and (st->>'licence_id')::uuid = lid, 'same licence extended: '||st; n := n + 1;
  expd := (today + make_interval(months => 3) + make_interval(months => 12))::date;
  assert (select expiry_date from public.licences where id = lid) = expd and (st->>'licence_expiry_date')::date = expd, 'expiry moved on by 12 months'; n := n + 1;
  assert (select count(*) from public.licences where membership_id = oma and status = 'active' and deleted_at is null) = 1, 'still one active licence'; n := n + 1;

  -- 6. running trial: superseded; paid licence ends one period after the trial's end
  perform set_config('request.jwt.claims', json_build_object('sub', admin_id, 'role', 'authenticated')::text, true);
  perform public.cmd_create_licence(omb, 'trial', today, today + 10);
  perform set_config('request.jwt.claims', '', true);
  select id into lid2 from public.licences where membership_id = omb and plan = 'trial';
  st := public.app_record_payment(cid, bb, null, 'upi', 'utr-778899', 500, null, null, 2, 'upi', null);
  assert (st->>'ok')::boolean and (st->>'licence_id')::uuid <> lid2, 'new paid licence for trial business: '||st; n := n + 1;
  assert (select status from public.licences where id = lid2) = 'revoked', 'trial superseded'; n := n + 1;
  assert (select expiry_date from public.licences where id = (st->>'licence_id')::uuid) = ((today + 10) + make_interval(months => 2))::date, 'trial days are kept: paid ends 2 months after trial end'; n := n + 1;
  assert (select count(*) from public.licences where membership_id = omb and status = 'active' and deleted_at is null) = 1, 'one active after trial conversion'; n := n + 1;

  -- 7. expired paid licence: a fresh period starts today
  perform set_config('request.jwt.claims', json_build_object('sub', admin_id, 'role', 'authenticated')::text, true);
  perform public.cmd_create_licence(omc, 'paid', today - 400, today - 30);
  perform set_config('request.jwt.claims', '', true);
  select id into lid2 from public.licences where membership_id = omc;
  st := public.app_record_payment(cid, bc, null, 'razorpay', 'pay_003', 300, null, null, 1, null, null);
  assert (st->>'ok')::boolean, 'renewal of expired licence: '||st; n := n + 1;
  assert (select status from public.licences where id = lid2) = 'revoked', 'expired licence closed'; n := n + 1;
  assert (select start_date = today and expiry_date = (today + make_interval(months => 1))::date from public.licences where id = (st->>'licence_id')::uuid), 'fresh period from today'; n := n + 1;

  -- 8. bad input is refused and logged, nothing is written
  cnt := (select count(*) from public.payments);
  assert public.app_record_payment(cid, ba, null, 'razorpay', 'bad1', 0, null, null, 1, null, null)->>'code' = 'invalid_request', 'amount 0'; n := n + 1;
  assert public.app_record_payment(cid, ba, null, 'razorpay', 'bad2', 10, null, null, 0, null, null)->>'code' = 'invalid_request', 'period 0'; n := n + 1;
  assert public.app_record_payment(cid, ba, null, 'razorpay', 'bad3', 10, 'rupees', null, 1, null, null)->>'code' = 'invalid_request', 'bad currency'; n := n + 1;
  assert public.app_record_payment(cid, ba, null, 'razorpay', 'bad4', 10, null, today + 30, 1, null, null)->>'code' = 'invalid_request', 'future paid_on'; n := n + 1;
  assert public.app_record_payment(cid, ba, null, '', 'bad5', 10, null, null, 1, null, null)->>'code' = 'invalid_request', 'missing provider'; n := n + 1;
  assert public.app_record_payment(cid, gen_random_uuid(), null, 'razorpay', 'bad6', 10, null, null, 1, null, null)->>'code' = 'not_found', 'unknown business'; n := n + 1;
  assert (select count(*) from public.payments) = cnt, 'nothing written for bad input'; n := n + 1;
  assert (select count(*) from public.event_log where event = 'payment.record' and outcome = 'denied' and client_id = cid::text) >= 7, 'denials logged against the client'; n := n + 1;

  -- 9. audit trail names the calling app and the reason
  assert (select count(*) from public.audit_log where table_name = 'licences' and row_id = lid and actor_type = 'service' and client_id = cid::text and reason like 'Payment razorpay pay_002%') = 1, 'licence change audited with client'; n := n + 1;
  assert (select count(*) from public.audit_log where table_name = 'payments' and row_id = pid and action = 'insert' and client_id = cid::text) = 1, 'payment insert audited with client'; n := n + 1;
  assert (select count(*) from public.event_log where event = 'payment.record' and outcome = 'succeeded' and client_id = cid::text) >= 4, 'successes logged'; n := n + 1;

  -- 10. reversal: new row, original untouched, once only, admin only, licence untouched
  r := pg_temp.as_user(gen_random_uuid(), format($$select public.cmd_reverse_payment(%L, 'refund')$$, pid));
  assert r is not null, 'non-admin cannot reverse'; n := n + 1;
  r := pg_temp.as_user(admin_id, format($$select public.cmd_reverse_payment(%L, 'customer refunded')$$, pid));
  assert r is null, 'reverse failed: '||coalesce(r,''); n := n + 1;
  assert (select count(*) from public.payments where kind = 'reversal' and reversal_of = pid and status = 'refunded' and amount = 1200) = 1, 'reversal row written'; n := n + 1;
  assert (select status = 'paid' from public.payments where id = pid), 'original payment untouched'; n := n + 1;
  r := pg_temp.as_user(admin_id, format($$select public.cmd_reverse_payment(%L, 'again')$$, pid));
  assert r like '%already reversed%', 'second reversal refused: '||coalesce(r,'allowed'); n := n + 1;
  assert (select expiry_date from public.licences where id = lid) = expd, 'reversal does not change the licence'; n := n + 1;
  begin delete from public.payments where id = pid; raise exception 'NOT BLOCKED'; exception when others then assert sqlerrm like 'Hard delete is not allowed%', 'payments cannot be deleted: '||sqlerrm; end; n := n + 1;

  -- 11. deactivate a client: key stops working
  r := pg_temp.as_user(admin_id, format($$select public.cmd_set_api_client_status(%L, 'inactive', 'key leaked')$$, cid));
  assert r is null, 'deactivate failed: '||coalesce(r,''); n := n + 1;
  assert public.app_authenticate_client(hash, 'ip-good2')->>'code' = 'unauthorized', 'inactive client refused'; n := n + 1;
  assert public.app_record_payment(cid, ba, null, 'razorpay', 'late1', 10, null, null, 1, null, null)->>'code' = 'unauthorized', 'inactive client cannot record'; n := n + 1;
  r := pg_temp.as_user(admin_id, format($$select public.cmd_set_api_client_status(%L, 'active', 'false alarm')$$, cid));
  assert r is null and (public.app_authenticate_client(hash, 'ip-good3')->>'ok')::boolean, 'reactivated'; n := n + 1;

  -- 12. brute force: 20 failures from one IP lock that IP out, even with the right key
  for i in 1..20 loop perform public.app_authenticate_client(encode(sha256(convert_to('guess'||i, 'utf8')), 'hex'), 'ip-bad'); end loop;
  assert public.app_authenticate_client(hash, 'ip-bad')->>'code' = 'rate_limited', 'IP locked out after 20 failures'; n := n + 1;
  assert (public.app_authenticate_client(hash, 'ip-other')->>'ok')::boolean, 'other IPs unaffected'; n := n + 1;

  -- 13. paying for a person: the payment names them by email
  nid := gen_random_uuid();
  insert into auth.users (id, email, aud, role) values (nid, 'payuser@example.com', 'authenticated', 'authenticated');
  insert into public.users (id, name, email, role) values (nid, 'Pay User', 'payuser@example.com', 'user');
  insert into public.memberships (user_id, business_id, role) values (nid, ba, 'user');
  select id into uam from public.memberships where user_id = nid and business_id = ba;
  assert private.access_state(nid, ba)->>'reason' = 'no_licence', 'user is blocked until paid'; n := n + 1;
  st := public.app_record_payment(cid, ba, null, 'upi', 'utr-user-1', 100, null, null, 1, 'upi', null, null, null, null, 'PayUser@Example.com');
  assert (st->>'ok')::boolean and (select membership_id = uam and plan = 'paid' from public.licences where id = (st->>'licence_id')::uuid), 'payment lands on the user: '||st; n := n + 1;
  assert (select membership_id = uam from public.payments where external_id = 'utr-user-1'), 'payment row names the person'; n := n + 1;
  assert (select expiry_date from public.licences where id = lid) = expd, 'the owner licence is not touched by a user payment'; n := n + 1;
  assert private.access_state(nid, ba)->>'mode' = 'full', 'paid user is in'; n := n + 1;
  assert public.app_record_payment(cid, ba, null, 'upi', 'utr-user-2', 100, null, null, 1, null, null, null, null, null, 'nobody@example.com')->>'code' = 'not_found', 'unknown person refused'; n := n + 1;
  -- invited, not signed in yet: prepaid credit starts when they join; unpaid invite cannot join
  insert into public.invites (business_id, email, name, role) values (ba, 'prepaid@example.com', 'Prepaid', 'user'), (ba, 'unpaid@example.com', 'Unpaid', 'user');
  st := public.app_record_payment(cid, ba, null, 'upi', 'utr-pre-1', 200, null, null, 2, 'upi', null, null, null, null, 'prepaid@example.com');
  assert (st->>'ok')::boolean and (st->>'credited_until_signin')::boolean, 'prepaid credit kept: '||st; n := n + 1;
  nid := gen_random_uuid();
  insert into auth.users (id, email, aud, role) values (nid, 'prepaid@example.com', 'authenticated', 'authenticated');
  st := public.app_claim_invite(nid, 'prepaid@example.com', 'Prepaid');
  assert (st->>'ok')::boolean and (st->>'claimed')::int = 1, 'paid invite can join: '||st; n := n + 1;
  assert (select start_date = today and expiry_date = (today + make_interval(months => 2))::date and status = 'active' and invite_id is null
            from public.licences where membership_id = (select id from public.memberships where user_id = nid and business_id = ba)), 'credit starts the day they join'; n := n + 1;
  assert (select count(*) from public.payments where external_id = 'utr-pre-1' and membership_id is not null) = 1, 'payment follows the person'; n := n + 1;
  nid := gen_random_uuid();
  insert into auth.users (id, email, aud, role) values (nid, 'unpaid@example.com', 'authenticated', 'authenticated');
  st := public.app_claim_invite(nid, 'unpaid@example.com', 'Unpaid');
  assert st->>'code' = 'licence_required' and not exists (select 1 from public.users where id = nid), 'an unpaid user cannot register: '||st; n := n + 1;

  raise exception 'PAYMENT TESTS PASSED (% checks)', n;
end $t$;
