-- Migration H: evaluate auth.uid() / my_role() once per query, not once per row (advisor auth_rls_initplan).
-- Same visibility rules as before; only the evaluation plan changes.
drop policy memberships_read on public.memberships;
create policy memberships_read on public.memberships for select to authenticated using (
  (select private.my_role()) = 'super_admin'
  or (deleted_at is null and (user_id = (select auth.uid()) or private.owns(business_id, false))));

drop policy users_read on public.users;
create policy users_read on public.users for select to authenticated using (
  id = (select auth.uid())
  or (select private.my_role()) = 'super_admin'
  or (deleted_at is null and exists (
        select 1 from public.memberships m
         where m.user_id = users.id and m.deleted_at is null and private.owns(m.business_id, false))));
