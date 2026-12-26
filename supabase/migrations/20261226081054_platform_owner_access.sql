CREATE TABLE IF NOT EXISTS public.platform_admins (
  user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.platform_admins ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.platform_admins FROM anon, authenticated;
GRANT SELECT ON public.platform_admins TO authenticated;
DROP POLICY IF EXISTS platform_admins_read_self ON public.platform_admins;
CREATE POLICY platform_admins_read_self
ON public.platform_admins FOR SELECT TO authenticated
USING (user_id = (SELECT auth.uid()));

CREATE OR REPLACE FUNCTION private.is_platform_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.platform_admins
    WHERE user_id = (SELECT auth.uid())
  );
$$;
REVOKE ALL ON FUNCTION private.is_platform_admin() FROM PUBLIC, anon;
GRANT USAGE ON SCHEMA private TO authenticated;
GRANT EXECUTE ON FUNCTION private.is_platform_admin() TO authenticated;

CREATE OR REPLACE FUNCTION public.is_platform_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT private.is_platform_admin();
$$;
REVOKE ALL ON FUNCTION public.is_platform_admin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_platform_admin() TO authenticated;

DROP POLICY IF EXISTS platform_admin_read_all_businesses ON public.businesses;
CREATE POLICY platform_admin_read_all_businesses
ON public.businesses FOR SELECT TO authenticated
USING ((SELECT private.is_platform_admin()));

DROP POLICY IF EXISTS platform_admin_read_all_profiles ON public.profiles;
CREATE POLICY platform_admin_read_all_profiles
ON public.profiles FOR SELECT TO authenticated
USING ((SELECT private.is_platform_admin()));

DROP POLICY IF EXISTS platform_admin_read_all_memberships ON public.business_memberships;
CREATE POLICY platform_admin_read_all_memberships
ON public.business_memberships FOR SELECT TO authenticated
USING ((SELECT private.is_platform_admin()));

-- Bootstrap the initial platform owner only when this account already exists.
INSERT INTO public.platform_admins(user_id)
SELECT id FROM auth.users WHERE lower(email)=lower('mederhoo@gmail.com')
ON CONFLICT (user_id) DO NOTHING;

NOTIFY pgrst, 'reload schema';
