-- Business team invitations and owner-controlled membership management.
ALTER TABLE public.business_memberships
  ADD COLUMN IF NOT EXISTS member_email text;

ALTER TABLE public.business_memberships
  DROP CONSTRAINT IF EXISTS business_memberships_member_email_normalized_check;
ALTER TABLE public.business_memberships
  ADD CONSTRAINT business_memberships_member_email_normalized_check
  CHECK (member_email IS NULL OR member_email = lower(trim(member_email)));

UPDATE public.business_memberships bm
SET member_email = lower(u.email)
FROM auth.users u
WHERE u.id = bm.user_id AND bm.member_email IS NULL AND u.email IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.business_invitations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  business_id uuid NOT NULL REFERENCES public.businesses(id) ON DELETE CASCADE,
  email text NOT NULL CHECK (
    email = lower(trim(email))
    AND email ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'
  ),
  role text NOT NULL CHECK (role IN ('admin','manager','cashier','viewer')),
  token_hash text NOT NULL UNIQUE CHECK (token_hash ~ '^[a-f0-9]{64}$'),
  invited_by uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  expires_at timestamptz NOT NULL DEFAULT (now() + interval '7 days'),
  accepted_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  accepted_at timestamptz,
  revoked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT business_invitations_acceptance_pair_check
    CHECK ((accepted_at IS NULL AND accepted_by IS NULL) OR (accepted_at IS NOT NULL AND accepted_by IS NOT NULL)),
  CONSTRAINT business_invitations_expiry_check CHECK (expires_at > created_at)
);

CREATE INDEX IF NOT EXISTS business_invitations_business_created_idx
  ON public.business_invitations (business_id, created_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS business_invitations_one_open_email_idx
  ON public.business_invitations (business_id, email)
  WHERE accepted_at IS NULL AND revoked_at IS NULL;

ALTER TABLE public.business_invitations ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS business_invitations_select_owner ON public.business_invitations;
CREATE POLICY business_invitations_select_owner
  ON public.business_invitations FOR SELECT TO authenticated
  USING (EXISTS (
    SELECT 1 FROM public.businesses b
    WHERE b.id = business_invitations.business_id
      AND b.owner_user_id = (SELECT auth.uid())
  ));

DROP POLICY IF EXISTS business_invitations_insert_owner ON public.business_invitations;
CREATE POLICY business_invitations_insert_owner
  ON public.business_invitations FOR INSERT TO authenticated
  WITH CHECK (
    invited_by = (SELECT auth.uid())
    AND EXISTS (
      SELECT 1 FROM public.businesses b
      WHERE b.id = business_invitations.business_id
        AND b.owner_user_id = (SELECT auth.uid())
    )
  );

GRANT SELECT, INSERT ON public.business_invitations TO authenticated;
REVOKE UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON public.business_invitations FROM anon, authenticated;

ALTER POLICY members_select_self ON public.business_memberships
  USING (
    user_id = (SELECT auth.uid())
    OR EXISTS (
      SELECT 1 FROM public.businesses b
      WHERE b.id = business_memberships.business_id
        AND b.owner_user_id = (SELECT auth.uid())
    )
  );

CREATE OR REPLACE FUNCTION public.create_business(p_name text)
RETURNS public.businesses
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_business public.businesses;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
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
$$;

CREATE OR REPLACE FUNCTION public.create_business_invitation(
  p_business_id uuid,
  p_email text,
  p_role text,
  p_token_hash text
)
RETURNS TABLE(invitation_id uuid, expires_at timestamptz)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_email text := lower(trim(coalesce(p_email,'')));
  v_invitation public.business_invitations;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.businesses b
    WHERE b.id = p_business_id AND b.owner_user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'Only the business owner can invite team members';
  END IF;
  IF v_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' THEN
    RAISE EXCEPTION 'Enter a valid email address';
  END IF;
  IF p_role NOT IN ('admin','manager','cashier','viewer') THEN
    RAISE EXCEPTION 'Choose a valid team role';
  END IF;
  IF coalesce(p_token_hash,'') !~ '^[a-f0-9]{64}$' THEN
    RAISE EXCEPTION 'Invalid invitation token';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.business_invitations i
    WHERE i.business_id = p_business_id
      AND i.email = v_email
      AND i.accepted_at IS NULL
      AND i.revoked_at IS NULL
  ) THEN
    RAISE EXCEPTION 'An open invitation already exists for this email. Revoke it before creating another.';
  END IF;

  INSERT INTO public.business_invitations(business_id,email,role,token_hash,invited_by)
  VALUES(p_business_id,v_email,p_role,p_token_hash,auth.uid())
  RETURNING * INTO v_invitation;

  invitation_id := v_invitation.id;
  expires_at := v_invitation.expires_at;
  RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION private.accept_business_invitation(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invitation public.business_invitations%rowtype;
  v_email text;
  v_confirmed_at timestamptz;
  v_business_name text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Sign in before accepting a business invitation';
  END IF;
  IF coalesce(p_token,'') !~ '^[a-f0-9]{64}$' THEN
    RAISE EXCEPTION 'This invitation link is invalid';
  END IF;

  SELECT lower(u.email), u.email_confirmed_at
    INTO v_email, v_confirmed_at
  FROM auth.users u
  WHERE u.id = auth.uid();

  IF v_email IS NULL OR v_confirmed_at IS NULL THEN
    RAISE EXCEPTION 'Verify your email address before accepting this invitation';
  END IF;

  SELECT * INTO v_invitation
  FROM public.business_invitations i
  WHERE i.token_hash = encode(extensions.digest(p_token,'sha256'),'hex')
    AND i.accepted_at IS NULL
    AND i.revoked_at IS NULL
    AND i.expires_at > now()
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'This invitation is invalid, expired, or already used';
  END IF;
  IF v_email <> v_invitation.email THEN
    RAISE EXCEPTION 'Sign in with the email address that received this invitation';
  END IF;

  SELECT b.name INTO v_business_name
  FROM public.businesses b
  WHERE b.id = v_invitation.business_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'The business for this invitation no longer exists';
  END IF;

  INSERT INTO public.business_memberships(business_id,user_id,member_email,role,status)
  VALUES(v_invitation.business_id,auth.uid(),v_email,v_invitation.role,'active')
  ON CONFLICT (business_id,user_id) DO UPDATE
    SET member_email = EXCLUDED.member_email,
        role = EXCLUDED.role,
        status = 'active'
    WHERE public.business_memberships.role <> 'owner';

  UPDATE public.business_invitations
  SET accepted_by = auth.uid(), accepted_at = now()
  WHERE id = v_invitation.id;

  RETURN jsonb_build_object(
    'business_id',v_invitation.business_id,
    'business_name',v_business_name,
    'role',v_invitation.role,
    'email',v_email
  );
END;
$$;

CREATE OR REPLACE FUNCTION private.change_business_member_role(
  p_business_id uuid, p_user_id uuid, p_role text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.businesses b
    WHERE b.id = p_business_id AND b.owner_user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'Only the business owner can change team roles';
  END IF;
  IF p_role NOT IN ('admin','manager','cashier','viewer') THEN
    RAISE EXCEPTION 'Choose a valid team role';
  END IF;

  UPDATE public.business_memberships
  SET role = p_role
  WHERE business_id = p_business_id
    AND user_id = p_user_id
    AND role <> 'owner'
    AND status <> 'suspended';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Active team member not found';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION private.suspend_business_member(
  p_business_id uuid, p_user_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.businesses b
    WHERE b.id = p_business_id AND b.owner_user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'Only the business owner can remove team members';
  END IF;
  IF p_user_id = auth.uid() THEN
    RAISE EXCEPTION 'The business owner cannot remove their own membership';
  END IF;

  UPDATE public.business_memberships
  SET status = 'suspended'
  WHERE business_id = p_business_id
    AND user_id = p_user_id
    AND role <> 'owner'
    AND status = 'active';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Active team member not found';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION private.revoke_business_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1
    FROM public.business_invitations i
    JOIN public.businesses b ON b.id = i.business_id
    WHERE i.id = p_invitation_id AND b.owner_user_id = auth.uid()
  ) THEN
    RAISE EXCEPTION 'Only the business owner can revoke invitations';
  END IF;

  UPDATE public.business_invitations
  SET revoked_at = now()
  WHERE id = p_invitation_id
    AND accepted_at IS NULL
    AND revoked_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Open invitation not found';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.accept_business_invitation(p_token text)
RETURNS jsonb
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$ SELECT private.accept_business_invitation(p_token); $$;

CREATE OR REPLACE FUNCTION public.change_business_member_role(
  p_business_id uuid, p_user_id uuid, p_role text
)
RETURNS void
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$ SELECT private.change_business_member_role(p_business_id,p_user_id,p_role); $$;

CREATE OR REPLACE FUNCTION public.suspend_business_member(
  p_business_id uuid, p_user_id uuid
)
RETURNS void
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$ SELECT private.suspend_business_member(p_business_id,p_user_id); $$;

CREATE OR REPLACE FUNCTION public.revoke_business_invitation(p_invitation_id uuid)
RETURNS void
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$ SELECT private.revoke_business_invitation(p_invitation_id); $$;

REVOKE ALL ON FUNCTION public.create_business_invitation(uuid,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_business_invitation(uuid,text,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.accept_business_invitation(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.accept_business_invitation(text) TO authenticated;
REVOKE ALL ON FUNCTION public.change_business_member_role(uuid,uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.change_business_member_role(uuid,uuid,text) TO authenticated;
REVOKE ALL ON FUNCTION public.suspend_business_member(uuid,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.suspend_business_member(uuid,uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.revoke_business_invitation(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.revoke_business_invitation(uuid) TO authenticated;

REVOKE ALL ON FUNCTION private.accept_business_invitation(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.accept_business_invitation(text) TO authenticated;
REVOKE ALL ON FUNCTION private.change_business_member_role(uuid,uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.change_business_member_role(uuid,uuid,text) TO authenticated;
REVOKE ALL ON FUNCTION private.suspend_business_member(uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.suspend_business_member(uuid,uuid) TO authenticated;
REVOKE ALL ON FUNCTION private.revoke_business_invitation(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.revoke_business_invitation(uuid) TO authenticated;
