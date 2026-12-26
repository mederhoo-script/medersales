ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS email text;
CREATE UNIQUE INDEX IF NOT EXISTS profiles_email_lower_uidx
ON public.profiles (lower(email))
WHERE email IS NOT NULL;

CREATE OR REPLACE FUNCTION private.handle_auth_user_profile()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.profiles(id,email,display_name)
  VALUES(
    NEW.id,
    NEW.email,
    NULLIF(COALESCE(NEW.raw_user_meta_data->>'display_name',NEW.raw_user_meta_data->>'full_name'),'')
  )
  ON CONFLICT (id) DO UPDATE
  SET email=EXCLUDED.email,
      display_name=COALESCE(public.profiles.display_name,EXCLUDED.display_name),
      updated_at=now();
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.handle_auth_user_profile() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS on_auth_user_profile_created ON auth.users;
CREATE TRIGGER on_auth_user_profile_created
AFTER INSERT OR UPDATE OF email, raw_user_meta_data ON auth.users
FOR EACH ROW EXECUTE FUNCTION private.handle_auth_user_profile();

INSERT INTO public.profiles(id,email,display_name)
SELECT u.id,u.email,NULLIF(COALESCE(u.raw_user_meta_data->>'display_name',u.raw_user_meta_data->>'full_name'),'')
FROM auth.users u
ON CONFLICT (id) DO UPDATE SET email=EXCLUDED.email;

DROP POLICY IF EXISTS profiles_read_self ON public.profiles;
CREATE POLICY profiles_read_self
ON public.profiles FOR SELECT TO authenticated
USING (id=(SELECT auth.uid()));

NOTIFY pgrst, 'reload schema';
