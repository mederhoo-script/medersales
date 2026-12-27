DROP POLICY IF EXISTS ai_usage_events_select_own ON public.ai_usage_events;
DROP POLICY IF EXISTS ai_usage_events_insert_own ON public.ai_usage_events;
DROP POLICY IF EXISTS ai_usage_events_update_own ON public.ai_usage_events;

CREATE POLICY ai_usage_events_select_own ON public.ai_usage_events
FOR SELECT TO authenticated
USING (
  user_id=(SELECT auth.uid())
  AND private.password_change_complete()
  AND private.is_business_member(business_id)
);

CREATE POLICY ai_usage_events_insert_own ON public.ai_usage_events
FOR INSERT TO authenticated
WITH CHECK (
  user_id=(SELECT auth.uid())
  AND private.password_change_complete()
  AND private.is_business_member(business_id)
);

CREATE POLICY ai_usage_events_update_own ON public.ai_usage_events
FOR UPDATE TO authenticated
USING (
  user_id=(SELECT auth.uid())
  AND private.password_change_complete()
  AND private.is_business_member(business_id)
)
WITH CHECK (
  user_id=(SELECT auth.uid())
  AND private.password_change_complete()
  AND private.is_business_member(business_id)
);

GRANT SELECT, INSERT ON TABLE public.ai_usage_events TO authenticated;
GRANT UPDATE (status,error_code,completed_at) ON TABLE public.ai_usage_events TO authenticated;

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
  v_per_minute integer;
  v_per_day integer;
  v_request_id uuid;
  v_daily_limit constant integer := 100;
  v_minute_limit constant integer := 10;
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'Sign in to use AI image recognition'; END IF;
  IF NOT private.password_change_complete() THEN RAISE EXCEPTION 'Change your temporary password before using AI'; END IF;
  IF p_mode NOT IN ('stock','sale') THEN RAISE EXCEPTION 'Invalid AI image workflow'; END IF;
  IF p_image_size_bytes IS NULL OR p_image_size_bytes NOT BETWEEN 1 AND 4194304 THEN RAISE EXCEPTION 'AI product photos must be 4 MB or smaller'; END IF;
  IF NOT private.is_business_member(p_business_id) THEN RAISE EXCEPTION 'You do not have access to this store'; END IF;
  IF p_mode='stock' AND NOT private.can_manage_inventory(p_business_id) THEN RAISE EXCEPTION 'You do not have permission to use AI for stock entry'; END IF;
  IF p_mode='sale' AND NOT private.can_record_sales(p_business_id) THEN RAISE EXCEPTION 'You do not have permission to use AI product matching at checkout'; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(v_user_id::text || ':' || p_business_id::text,0));

  SELECT count(*) INTO v_per_minute
  FROM public.ai_usage_events
  WHERE user_id=v_user_id AND business_id=p_business_id
    AND created_at >= now() - interval '1 minute';
  IF v_per_minute >= v_minute_limit THEN RAISE EXCEPTION 'AI image limit reached. Wait a minute before trying again'; END IF;

  SELECT count(*) INTO v_per_day
  FROM public.ai_usage_events
  WHERE user_id=v_user_id AND business_id=p_business_id
    AND created_at >= date_trunc('day',now());
  IF v_per_day >= v_daily_limit THEN RAISE EXCEPTION 'You have reached the daily AI image limit of 100 for this store'; END IF;

  INSERT INTO public.ai_usage_events(business_id,user_id,mode,model_id,image_size_bytes)
  VALUES(p_business_id,v_user_id,p_mode,left(coalesce(p_model_id,'vmc/medersales-product-photo'),120),p_image_size_bytes)
  RETURNING id INTO v_request_id;

  RETURN jsonb_build_object('request_id',v_request_id,'remaining_today',greatest(v_daily_limit-v_per_day-1,0),'daily_limit',v_daily_limit);
END;
$function$;

CREATE OR REPLACE FUNCTION public.finish_ai_image_request(
  p_request_id uuid,
  p_status text,
  p_error_code text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO ''
AS $function$
DECLARE v_updated integer;
BEGIN
  IF auth.uid() IS NULL OR NOT private.password_change_complete() THEN RETURN false; END IF;
  IF p_status IS NULL OR p_status NOT IN ('succeeded','failed') THEN RAISE EXCEPTION 'Invalid AI request status'; END IF;
  UPDATE public.ai_usage_events
  SET status=p_status,error_code=left(coalesce(p_error_code,''),64),completed_at=now()
  WHERE id=p_request_id AND user_id=auth.uid() AND status='started';
  GET DIAGNOSTICS v_updated = ROW_COUNT;
  RETURN v_updated=1;
END;
$function$;

REVOKE ALL ON FUNCTION public.reserve_ai_image_request(uuid,text,integer,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reserve_ai_image_request(uuid,text,integer,text) TO authenticated;
REVOKE ALL ON FUNCTION public.finish_ai_image_request(uuid,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finish_ai_image_request(uuid,text,text) TO authenticated;
