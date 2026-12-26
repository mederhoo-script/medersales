-- Fold platform-owner visibility into existing SELECT policies to avoid duplicate permissive RLS checks.
DROP POLICY IF EXISTS platform_admin_read_all_memberships ON public.business_memberships;
ALTER POLICY members_select_self ON public.business_memberships
  USING (
    user_id=(SELECT auth.uid())
    OR private.can_manage_team(business_id)
    OR (SELECT private.is_platform_admin())
  );

DROP POLICY IF EXISTS platform_admin_read_all_businesses ON public.businesses;
ALTER POLICY businesses_select_member ON public.businesses
  USING (
    owner_user_id=(SELECT auth.uid())
    OR private.is_business_member(id)
    OR (SELECT private.is_platform_admin())
  );

DROP POLICY IF EXISTS platform_admin_read_all_profiles ON public.profiles;
DROP POLICY IF EXISTS profiles_select_own ON public.profiles;
ALTER POLICY profiles_read_self ON public.profiles
  USING (
    id=(SELECT auth.uid())
    OR (SELECT private.is_platform_admin())
  );

NOTIFY pgrst, 'reload schema';
