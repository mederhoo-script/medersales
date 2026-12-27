CREATE OR REPLACE FUNCTION public.create_business(p_name text)
RETURNS public.businesses
LANGUAGE plpgsql
SET search_path TO ''
AS $function$
DECLARE v_business public.businesses;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF NOT private.password_change_complete() THEN
    RAISE EXCEPTION 'Change your temporary password before creating or accessing a business';
  END IF;
  IF length(trim(coalesce(p_name,''))) NOT BETWEEN 1 AND 120 THEN
    RAISE EXCEPTION 'Enter a valid business name';
  END IF;
  INSERT INTO public.businesses(name,owner_user_id)
  VALUES(trim(p_name),auth.uid())
  RETURNING * INTO v_business;
  INSERT INTO public.business_memberships(business_id,user_id,member_email,role,status)
  VALUES(v_business.id,auth.uid(),lower(auth.jwt()->>'email'),'owner','active');
  RETURN v_business;
END;
$function$;

CREATE OR REPLACE FUNCTION private.accept_business_invitation(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_invitation public.business_invitations%rowtype;
  v_email text;
  v_confirmed_at timestamptz;
  v_business_name text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Sign in before accepting a business invitation'; END IF;
  IF NOT private.password_change_complete() THEN RAISE EXCEPTION 'Change your temporary password before accepting a business invitation'; END IF;
  IF coalesce(p_token,'') !~ '^[a-f0-9]{64}$' THEN RAISE EXCEPTION 'This invitation link is invalid'; END IF;
  SELECT lower(u.email),u.email_confirmed_at INTO v_email,v_confirmed_at FROM auth.users u WHERE u.id=auth.uid();
  IF v_email IS NULL OR v_confirmed_at IS NULL THEN RAISE EXCEPTION 'Verify your email address before accepting this invitation'; END IF;
  SELECT * INTO v_invitation FROM public.business_invitations i
  WHERE i.token_hash=encode(extensions.digest(p_token,'sha256'),'hex')
    AND i.accepted_at IS NULL AND i.revoked_at IS NULL AND i.expires_at>now()
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'This invitation is invalid, expired, or already used'; END IF;
  IF v_email<>v_invitation.email THEN RAISE EXCEPTION 'Sign in with the email address that received this invitation'; END IF;
  SELECT b.name INTO v_business_name FROM public.businesses b WHERE b.id=v_invitation.business_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'The business for this invitation no longer exists'; END IF;
  INSERT INTO public.business_memberships(business_id,user_id,member_email,role,status)
  VALUES(v_invitation.business_id,auth.uid(),v_email,v_invitation.role,'active')
  ON CONFLICT (business_id,user_id) DO UPDATE
    SET member_email=EXCLUDED.member_email,role=EXCLUDED.role,status='active'
    WHERE public.business_memberships.role<>'owner';
  UPDATE public.business_invitations SET accepted_by=auth.uid(),accepted_at=now() WHERE id=v_invitation.id;
  RETURN jsonb_build_object('business_id',v_invitation.business_id,'business_name',v_business_name,'role',v_invitation.role,'email',v_email);
END;
$function$;

DROP POLICY IF EXISTS businesses_insert_owner ON public.businesses;
CREATE POLICY businesses_insert_owner ON public.businesses
FOR INSERT TO authenticated
WITH CHECK (owner_user_id=(SELECT auth.uid()) AND private.password_change_complete());

DROP POLICY IF EXISTS businesses_select_member ON public.businesses;
CREATE POLICY businesses_select_member ON public.businesses
FOR SELECT TO authenticated
USING (
  (owner_user_id=(SELECT auth.uid()) AND private.password_change_complete())
  OR private.is_business_member(id)
  OR (SELECT private.is_platform_admin())
);

DROP POLICY IF EXISTS businesses_update_owner ON public.businesses;
CREATE POLICY businesses_update_owner ON public.businesses
FOR UPDATE TO authenticated
USING (owner_user_id=(SELECT auth.uid()) AND private.password_change_complete())
WITH CHECK (owner_user_id=(SELECT auth.uid()) AND private.password_change_complete());

DROP POLICY IF EXISTS members_insert_self_or_owner ON public.business_memberships;
CREATE POLICY members_insert_self_or_owner ON public.business_memberships
FOR INSERT TO authenticated
WITH CHECK (
  user_id=(SELECT auth.uid())
  AND private.password_change_complete()
  AND EXISTS (
    SELECT 1 FROM public.businesses b
    WHERE b.id=business_memberships.business_id
      AND b.owner_user_id=(SELECT auth.uid())
      AND private.password_change_complete()
  )
);
