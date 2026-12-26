-- Allow authorised store admins to read their business team without recursive RLS.
CREATE OR REPLACE FUNCTION private.can_manage_team(p_business_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT (SELECT auth.uid()) IS NOT NULL
    AND EXISTS (
      SELECT 1 FROM public.businesses b
      WHERE b.id=p_business_id
        AND (
          b.owner_user_id=(SELECT auth.uid())
          OR EXISTS (
            SELECT 1 FROM public.business_memberships bm
            WHERE bm.business_id=b.id
              AND bm.user_id=(SELECT auth.uid())
              AND bm.status='active'
              AND bm.role='admin'
          )
        )
    );
$$;
REVOKE ALL ON FUNCTION private.can_manage_team(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.can_manage_team(uuid) TO authenticated;

DROP POLICY IF EXISTS members_select_self ON public.business_memberships;
CREATE POLICY members_select_self
  ON public.business_memberships
  FOR SELECT TO authenticated
  USING (
    user_id=(SELECT auth.uid())
    OR private.can_manage_team(business_id)
  );

NOTIFY pgrst, 'reload schema';
