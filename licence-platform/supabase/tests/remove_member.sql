-- Removing a person cleans up their licence and holds (migration R). Rolls back on purpose.
do $t$
declare admin_id uuid; o uuid := gen_random_uuid(); u uuid := gen_random_uuid(); bid uuid; omid uuid; umid uuid; st jsonb; ulic uuid; t date := (now() at time zone 'Asia/Kolkata')::date; n int := 0;
begin
  select id into admin_id from public.users where role='super_admin' and deleted_at is null limit 1;
  perform set_config('request.jwt.claims', json_build_object('sub', admin_id, 'role', 'authenticated')::text, true);
  perform public.cmd_create_business('Remove Test', 'rm.owner@example.com', 'Owner');
  select id into bid from public.businesses where name='Remove Test';
  insert into auth.users (id,email,aud,role) values (o,'rm.owner@example.com','authenticated','authenticated'),(u,'rm.user@example.com','authenticated','authenticated');
  insert into public.users (id,name,email,role) values (o,'O','rm.owner@example.com','user'),(u,'U','rm.user@example.com','user');
  insert into public.memberships (user_id,business_id,role) values (o,bid,'business_owner'),(u,bid,'user');
  update public.businesses set owner_id=o where id=bid;
  select id into omid from public.memberships where user_id=o and business_id=bid; select id into umid from public.memberships where user_id=u and business_id=bid;
  insert into public.licences (business_id,membership_id,plan,start_date,expiry_date,status) values (bid,omid,'paid',t-1,t+60,'active'),(bid,umid,'paid',t-1,t+30,'active');
  select id into ulic from public.licences where membership_id=umid;
  perform public.cmd_place_hold('membership', umid, 'policy', 'review');
  st := public.cmd_remove_member(umid, 'left the team');
  assert (st->>'licences_removed')::int = 1 and (st->>'holds_released')::int = 1, 'counts '||st; n:=n+1;
  assert (select deleted_at is not null and delete_reason like 'Person removed%' from public.licences where id=ulic), 'licence soft-deleted'; n:=n+1;
  assert not exists (select 1 from public.holds where target_id=umid and released_at is null), 'hold released'; n:=n+1;
  assert private.access_state(u,bid)->>'reason'='not_member', 'blocked'; n:=n+1;
  assert exists (select 1 from public.licences where id=ulic) and exists (select 1 from public.audit_log where table_name='licences' and row_id=ulic and reason='left the team'), 'kept and audited'; n:=n+1;
  assert private.access_state(o,bid)->>'mode'='full', 'owner unaffected'; n:=n+1;
  raise exception 'REMOVE CLEANUP TESTS PASSED (%)', n;
end $t$;
