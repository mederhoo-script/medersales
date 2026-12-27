DROP POLICY IF EXISTS platform_admins_read_self ON public.platform_admins;
CREATE POLICY platform_admins_read_self ON public.platform_admins
FOR SELECT TO authenticated
USING (user_id=(SELECT auth.uid()) AND private.password_change_complete());
