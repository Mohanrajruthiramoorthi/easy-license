-- Per-person licences (migration P). Rolls back on purpose (ends with a raise).
do $$
declare b uuid; om uuid; ou uuid; um uuid; uu uuid; r jsonb; cl uuid; inv uuid; n int := 0; t date := (now() at time zone 'Asia/Kolkata')::date;
begin
  select m.business_id, m.id, m.user_id into b, om, ou from public.memberships m
   where m.role='business_owner' and m.deleted_at is null and exists (select 1 from public.memberships x where x.business_id=m.business_id and x.role='user' and x.deleted_at is null) limit 1;
  select id, user_id into um, uu from public.memberships where business_id=b and role='user' and deleted_at is null limit 1;
  insert into public.api_clients(name,key_prefix,key_hash,status) values ('Test client','tt','x'||gen_random_uuid(),'active') returning id into cl;
  if private.access_state(uu,b)->>'mode' <> 'full' then raise exception 'T1 user should be full'; end if; n:=n+1;
  update public.licences set expiry_date = t-1, start_date = t-30 where membership_id=om and status='active';
  r := private.access_state(uu,b);
  if r->>'mode'<>'blocked' or r->>'reason'<>'owner_licence_lapsed' then raise exception 'T2 %', r; end if; n:=n+1;
  if private.access_state(ou,b)->>'mode'<>'read_only' then raise exception 'T3 owner read_only'; end if; n:=n+1;
  r := public.app_record_payment(cl,b,null,'upi','T-'||gen_random_uuid(),100,'INR',null,1,'upi',null,null,null,null,null);
  if not (r->>'ok')::boolean then raise exception 'T5 %', r; end if; n:=n+1;
  if private.access_state(uu,b)->>'mode'<>'full' then raise exception 'T6 user full again'; end if; n:=n+1;
  r := public.app_record_payment(cl,b,null,'upi','T-'||gen_random_uuid(),100,'INR',null,2,'upi',null,null,null,null,(select email from public.users where id=uu));
  if (r->>'licence_expiry_date')::date <= t+31 then raise exception 'T7 %', r; end if; n:=n+1;
  r := public.app_record_payment(cl,b,null,'upi','T-'||gen_random_uuid(),100,'INR',null,1,'upi',null,null,null,null,'nobody@example.com');
  if r->>'code' is distinct from 'not_found' then raise exception 'T8 %', r; end if; n:=n+1;
  insert into public.invites(business_id,email,name,role) values (b,'prepaid-t@example.com','P','user') returning id into inv;
  r := public.app_record_payment(cl,b,null,'upi','T-'||gen_random_uuid(),100,'INR',null,3,'upi',null,null,null,null,'prepaid-t@example.com');
  if not (r->>'credited_until_signin')::boolean then raise exception 'T9 %', r; end if; n:=n+1;
  raise exception 'PER-PERSON TESTS PASSED (%)', n;
end $$;
