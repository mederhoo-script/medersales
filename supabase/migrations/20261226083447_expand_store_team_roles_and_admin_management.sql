-- Expand store team roles and let store admins manage non-owner staff.
ALTER TABLE public.business_memberships
  DROP CONSTRAINT IF EXISTS business_memberships_role_check;
ALTER TABLE public.business_memberships
  ADD CONSTRAINT business_memberships_role_check
  CHECK (role IN ('owner','admin','manager','sales_manager','salesperson','inventory_manager','cashier','viewer'));

ALTER TABLE public.business_invitations
  DROP CONSTRAINT IF EXISTS business_invitations_role_check;
ALTER TABLE public.business_invitations
  ADD CONSTRAINT business_invitations_role_check
  CHECK (role IN ('admin','manager','sales_manager','salesperson','inventory_manager','cashier','viewer'));

CREATE OR REPLACE FUNCTION private.can_manage_inventory(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','inventory_manager'));
$$;
CREATE OR REPLACE FUNCTION private.can_manage_finance(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager'));
$$;
CREATE OR REPLACE FUNCTION private.can_manage_customers(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','sales_manager','salesperson','cashier'));
$$;
CREATE OR REPLACE FUNCTION private.can_manage_suppliers(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','inventory_manager'));
$$;
CREATE OR REPLACE FUNCTION private.can_record_sales(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','sales_manager','salesperson','cashier'));
$$;
CREATE OR REPLACE FUNCTION private.can_view_financials(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','sales_manager','viewer'));
$$;
CREATE OR REPLACE FUNCTION private.can_view_suppliers(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active' AND bm.role IN ('owner','admin','manager','inventory_manager','viewer'));
$$;

CREATE OR REPLACE FUNCTION private.can_manage_team(p_business_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.businesses b WHERE b.id=p_business_id
      AND (b.owner_user_id=(SELECT auth.uid()) OR EXISTS (
        SELECT 1 FROM public.business_memberships bm
        WHERE bm.business_id=b.id AND bm.user_id=(SELECT auth.uid())
          AND bm.status='active' AND bm.role='admin'
      ))
  );
$$;
REVOKE ALL ON FUNCTION private.can_manage_team(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.can_manage_team(uuid) TO authenticated;

DROP POLICY IF EXISTS business_invitations_select_owner ON public.business_invitations;
CREATE POLICY business_invitations_select_owner ON public.business_invitations
  FOR SELECT TO authenticated USING (private.can_manage_team(business_id));
DROP POLICY IF EXISTS business_invitations_insert_owner ON public.business_invitations;
CREATE POLICY business_invitations_insert_owner ON public.business_invitations
  FOR INSERT TO authenticated
  WITH CHECK (invited_by=(SELECT auth.uid()) AND private.can_manage_team(business_id));

CREATE OR REPLACE FUNCTION public.create_business_invitation(
  p_business_id uuid, p_email text, p_role text, p_token_hash text
)
RETURNS TABLE(invitation_id uuid, expires_at timestamptz)
LANGUAGE plpgsql SECURITY INVOKER SET search_path = ''
AS $$
DECLARE
  v_email text := lower(trim(coalesce(p_email,'')));
  v_invitation public.business_invitations;
  v_is_owner boolean;
BEGIN
  IF auth.uid() IS NULL OR NOT private.can_manage_team(p_business_id) THEN
    RAISE EXCEPTION 'Only the store owner or an authorised store admin can invite team members';
  END IF;
  SELECT EXISTS (SELECT 1 FROM public.businesses b WHERE b.id=p_business_id AND b.owner_user_id=auth.uid()) INTO v_is_owner;
  IF v_email !~ '^[^[:space:]@]+@[^[:space:]@]+\\.[^[:space:]@]+$' THEN RAISE EXCEPTION 'Enter a valid email address'; END IF;
  IF p_role NOT IN ('admin','manager','sales_manager','salesperson','inventory_manager','cashier','viewer') THEN RAISE EXCEPTION 'Choose a valid team role'; END IF;
  IF p_role='admin' AND NOT v_is_owner THEN RAISE EXCEPTION 'Only the store owner can invite another store admin'; END IF;
  IF coalesce(p_token_hash,'') !~ '^[a-f0-9]{64}$' THEN RAISE EXCEPTION 'Invalid invitation token'; END IF;
  IF EXISTS (SELECT 1 FROM public.business_invitations i WHERE i.business_id=p_business_id AND i.email=v_email AND i.accepted_at IS NULL AND i.revoked_at IS NULL) THEN
    RAISE EXCEPTION 'An open invitation already exists for this email. Revoke it before creating another.';
  END IF;
  INSERT INTO public.business_invitations(business_id,email,role,token_hash,invited_by)
  VALUES(p_business_id,v_email,p_role,p_token_hash,auth.uid()) RETURNING * INTO v_invitation;
  invitation_id:=v_invitation.id; expires_at:=v_invitation.expires_at; RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION private.change_business_member_role(p_business_id uuid,p_user_id uuid,p_role text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE v_is_owner boolean; v_target_role text;
BEGIN
  IF auth.uid() IS NULL OR NOT private.can_manage_team(p_business_id) THEN RAISE EXCEPTION 'Only the store owner or an authorised store admin can manage team roles'; END IF;
  SELECT EXISTS (SELECT 1 FROM public.businesses b WHERE b.id=p_business_id AND b.owner_user_id=auth.uid()) INTO v_is_owner;
  SELECT role INTO v_target_role FROM public.business_memberships WHERE business_id=p_business_id AND user_id=p_user_id;
  IF v_target_role IS NULL OR v_target_role='owner' THEN RAISE EXCEPTION 'Active team member not found'; END IF;
  IF NOT v_is_owner AND v_target_role='admin' THEN RAISE EXCEPTION 'Only the store owner can change another admin account'; END IF;
  IF p_role NOT IN ('admin','manager','sales_manager','salesperson','inventory_manager','cashier','viewer') THEN RAISE EXCEPTION 'Choose a valid team role'; END IF;
  IF p_role='admin' AND NOT v_is_owner THEN RAISE EXCEPTION 'Only the store owner can promote a team member to admin'; END IF;
  UPDATE public.business_memberships SET role=p_role WHERE business_id=p_business_id AND user_id=p_user_id AND role<>'owner' AND status<>'suspended';
  IF NOT FOUND THEN RAISE EXCEPTION 'Active team member not found'; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION private.suspend_business_member(p_business_id uuid,p_user_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE v_is_owner boolean; v_target_role text;
BEGIN
  IF auth.uid() IS NULL OR NOT private.can_manage_team(p_business_id) THEN RAISE EXCEPTION 'Only the store owner or an authorised store admin can remove team members'; END IF;
  IF p_user_id=(SELECT auth.uid()) THEN RAISE EXCEPTION 'You cannot suspend your own membership'; END IF;
  SELECT EXISTS (SELECT 1 FROM public.businesses b WHERE b.id=p_business_id AND b.owner_user_id=auth.uid()) INTO v_is_owner;
  SELECT role INTO v_target_role FROM public.business_memberships WHERE business_id=p_business_id AND user_id=p_user_id;
  IF v_target_role IS NULL OR v_target_role='owner' THEN RAISE EXCEPTION 'Active team member not found'; END IF;
  IF NOT v_is_owner AND v_target_role='admin' THEN RAISE EXCEPTION 'Only the store owner can suspend another admin account'; END IF;
  UPDATE public.business_memberships SET status='suspended' WHERE business_id=p_business_id AND user_id=p_user_id AND role<>'owner' AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Active team member not found'; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION private.revoke_business_invitation(p_invitation_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE v_business_id uuid; v_role text; v_is_owner boolean;
BEGIN
  SELECT i.business_id,i.role INTO v_business_id,v_role FROM public.business_invitations i WHERE i.id=p_invitation_id;
  IF v_business_id IS NULL OR auth.uid() IS NULL OR NOT private.can_manage_team(v_business_id) THEN RAISE EXCEPTION 'Only the store owner or an authorised store admin can revoke invitations'; END IF;
  SELECT EXISTS (SELECT 1 FROM public.businesses b WHERE b.id=v_business_id AND b.owner_user_id=auth.uid()) INTO v_is_owner;
  IF v_role='admin' AND NOT v_is_owner THEN RAISE EXCEPTION 'Only the store owner can revoke an admin invitation'; END IF;
  UPDATE public.business_invitations SET revoked_at=now() WHERE id=p_invitation_id AND accepted_at IS NULL AND revoked_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'Open invitation not found'; END IF;
END;
$$;

NOTIFY pgrst, 'reload schema';
