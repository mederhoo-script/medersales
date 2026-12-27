CREATE OR REPLACE FUNCTION public.reserve_ai_image_request(
  p_business_id uuid,
  p_mode text,
  p_image_size_bytes integer,
  p_model_id text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_request_id uuid;
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'Sign in to use AI image recognition'; END IF;
  IF NOT private.password_change_complete() THEN RAISE EXCEPTION 'Change your temporary password before using AI'; END IF;
  IF p_mode NOT IN ('stock','sale') THEN RAISE EXCEPTION 'Invalid AI image workflow'; END IF;
  IF p_image_size_bytes IS NULL OR p_image_size_bytes NOT BETWEEN 1 AND 4194304 THEN
    RAISE EXCEPTION 'AI product photos must be 4 MB or smaller';
  END IF;
  IF NOT private.is_business_member(p_business_id) THEN RAISE EXCEPTION 'You do not have access to this store'; END IF;
  IF p_mode='stock' AND NOT private.can_manage_inventory(p_business_id) THEN
    RAISE EXCEPTION 'You do not have permission to use AI for stock entry';
  END IF;
  IF p_mode='sale' AND NOT private.can_record_sales(p_business_id) THEN
    RAISE EXCEPTION 'You do not have permission to use AI product matching at checkout';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(v_user_id::text || ':' || p_business_id::text,0));

  INSERT INTO public.ai_usage_events(business_id,user_id,mode,model_id,image_size_bytes)
  VALUES(p_business_id,v_user_id,p_mode,left(coalesce(p_model_id,'gemini-3.8-flash'),120),p_image_size_bytes)
  RETURNING id INTO v_request_id;

  RETURN jsonb_build_object('request_id',v_request_id);
END;
$function$;

REVOKE ALL ON FUNCTION public.reserve_ai_image_request(uuid,text,integer,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reserve_ai_image_request(uuid,text,integer,text) TO authenticated;
