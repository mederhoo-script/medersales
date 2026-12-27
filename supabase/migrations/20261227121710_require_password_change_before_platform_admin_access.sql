CREATE OR REPLACE FUNCTION private.is_platform_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path TO ''
AS $function$
  SELECT private.password_change_complete() AND EXISTS (
    SELECT 1 FROM public.platform_admins
    WHERE user_id=(SELECT auth.uid())
  );
$function$;
