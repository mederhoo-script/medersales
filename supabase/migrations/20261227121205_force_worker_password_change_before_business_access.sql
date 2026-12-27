CREATE OR REPLACE FUNCTION private.password_change_complete()
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path TO ''
AS $function$
  SELECT coalesce(auth.jwt() -> 'app_metadata' ->> 'must_change_password', 'false') <> 'true';
$function$;
REVOKE ALL ON FUNCTION private.password_change_complete() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.password_change_complete() TO authenticated;

CREATE OR REPLACE FUNCTION private.is_business_member(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path TO ''
AS $function$
  SELECT private.password_change_complete() AND EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid()) AND bm.status='active'
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_manage_inventory(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path TO ''
AS $function$
  SELECT private.password_change_complete() AND EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','inventory_manager')
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_manage_product_prices(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path TO ''
AS $function$
  SELECT private.password_change_complete() AND EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager')
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_manage_finance(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path TO ''
AS $function$
  SELECT private.password_change_complete() AND EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager')
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_manage_suppliers(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path TO ''
AS $function$
  SELECT private.password_change_complete() AND EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','inventory_manager')
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_manage_team(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$
  SELECT private.password_change_complete() AND (SELECT auth.uid()) IS NOT NULL
    AND EXISTS (
      SELECT 1 FROM public.businesses b
      WHERE b.id=p_business_id AND (
        b.owner_user_id=(SELECT auth.uid())
        OR EXISTS (
          SELECT 1 FROM public.business_memberships bm
          WHERE bm.business_id=b.id AND bm.user_id=(SELECT auth.uid())
            AND bm.status='active' AND bm.role='admin'
        )
      )
    );
$function$;

CREATE OR REPLACE FUNCTION private.can_record_sales(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path TO ''
AS $function$
  SELECT private.password_change_complete() AND EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','sales_manager','salesperson','cashier')
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_financials(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path TO ''
AS $function$
  SELECT private.password_change_complete() AND EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','sales_manager','viewer')
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_manage_customers(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path TO ''
AS $function$
  SELECT private.password_change_complete() AND EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','sales_manager','salesperson','cashier')
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_suppliers(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path TO ''
AS $function$
  SELECT private.password_change_complete() AND EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','inventory_manager','viewer')
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_write_business(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SET search_path TO ''
AS $function$
  SELECT private.password_change_complete() AND EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','cashier')
  );
$function$;

DROP POLICY IF EXISTS members_select_self ON public.business_memberships;
CREATE POLICY members_select_self ON public.business_memberships
FOR SELECT TO authenticated
USING (
  (user_id=(SELECT auth.uid()) AND private.password_change_complete())
  OR private.can_manage_team(business_id)
  OR (SELECT private.is_platform_admin())
);
