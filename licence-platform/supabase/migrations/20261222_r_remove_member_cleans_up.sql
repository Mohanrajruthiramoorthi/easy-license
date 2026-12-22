-- Migration R: removing someone from a business also removes what hangs off that membership.
-- Soft only (nothing is hard-deleted, all audited): their licence is soft-deleted and any open hold on the membership is released.
-- Payments stay: the ledger is append-only and is never edited or deleted.
create or replace function public.cmd_remove_member(p_membership uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare r text := private.need_reason(p_reason); m record; b record; nxt uuid; lic int; holds int;
begin
  select id, user_id, business_id, role into m from public.memberships where id = p_membership and deleted_at is null;
  if not found then raise exception 'Membership not found'; end if;
  if private.my_role() = 'super_admin' then null;
  elsif private.owns(m.business_id, true) and m.role = 'user' then null;
  else raise exception 'Not allowed' using errcode = '42501'; end if;
  perform private.begin_command(r);
  update public.memberships set deleted_at = now(), deleted_by = auth.uid(), delete_reason = r where id = p_membership;
  update public.licences set deleted_at = now(), deleted_by = auth.uid(), delete_reason = 'Person removed from the business: ' || r
   where membership_id = p_membership and deleted_at is null;
  get diagnostics lic = row_count;
  update public.holds set released_at = now(), released_by = auth.uid(), release_note = 'Released: person removed from the business'
   where target_type = 'membership' and target_id = p_membership and released_at is null;
  get diagnostics holds = row_count;
  select id, owner_id into b from public.businesses where id = m.business_id;
  if b.owner_id = m.user_id then
    select user_id into nxt from public.memberships
     where business_id = m.business_id and role = 'business_owner' and deleted_at is null and status = 'active' order by created_at limit 1;
    update public.businesses set owner_id = nxt where id = m.business_id;
  end if;
  return jsonb_build_object('ok', true, 'licences_removed', lic, 'holds_released', holds);
end $$;

-- clean up what earlier removals left behind
select private.set_context(null, 'system', 'migration', null, null, 'Clean up licences left behind by removed people (migration R)');
update public.licences l set deleted_at = now(), delete_reason = 'Person removed from the business (cleanup, migration R)'
  from public.memberships m where m.id = l.membership_id and m.deleted_at is not null and l.deleted_at is null;
select private.lock_api_functions();
