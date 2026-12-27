DROP POLICY IF EXISTS profiles_insert_own ON public.profiles;
CREATE POLICY profiles_insert_own ON public.profiles
FOR INSERT TO authenticated
WITH CHECK (id=(SELECT auth.uid()) AND private.password_change_complete());

DROP POLICY IF EXISTS profiles_read_self ON public.profiles;
CREATE POLICY profiles_read_self ON public.profiles
FOR SELECT TO authenticated
USING (
  (id=(SELECT auth.uid()) AND private.password_change_complete())
  OR (SELECT private.is_platform_admin())
);

DROP POLICY IF EXISTS profiles_update_own ON public.profiles;
CREATE POLICY profiles_update_own ON public.profiles
FOR UPDATE TO authenticated
USING (id=(SELECT auth.uid()) AND private.password_change_complete())
WITH CHECK (id=(SELECT auth.uid()) AND private.password_change_complete());
