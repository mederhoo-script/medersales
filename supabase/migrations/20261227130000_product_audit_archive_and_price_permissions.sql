-- Product lifecycle audit, safe archive/restore, and restricted price editing.
-- Stock quantities remain writable only through audited inventory RPCs.

CREATE TABLE IF NOT EXISTS public.product_audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  business_id uuid NOT NULL,
  product_id uuid NOT NULL,
  product_name text NOT NULL,
  action text NOT NULL CHECK (action IN ('created','updated','price_changed','stock_changed','archived','restored','deleted')),
  old_values jsonb,
  new_values jsonb,
  reason text,
  actor_id uuid,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS product_audit_logs_business_created_idx
  ON public.product_audit_logs (business_id, created_at DESC);
CREATE INDEX IF NOT EXISTS product_audit_logs_product_created_idx
  ON public.product_audit_logs (business_id, product_id, created_at DESC);

ALTER TABLE public.product_audit_logs ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS product_audit_logs_read_inventory_managers ON public.product_audit_logs;
CREATE POLICY product_audit_logs_read_inventory_managers
  ON public.product_audit_logs FOR SELECT TO authenticated
  USING (private.can_manage_inventory(business_id));
GRANT SELECT ON public.product_audit_logs TO authenticated;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON public.product_audit_logs FROM anon, authenticated;

CREATE OR REPLACE FUNCTION private.audit_product_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_old jsonb;
  v_new jsonb;
  v_action text;
  v_business_id uuid;
  v_product_id uuid;
  v_product_name text;
BEGIN
  IF TG_OP = 'INSERT' THEN
    v_new := to_jsonb(NEW);
    v_business_id := NEW.business_id;
    v_product_id := NEW.id;
    v_product_name := NEW.name;
    v_action := 'created';
  ELSIF TG_OP = 'DELETE' THEN
    v_old := to_jsonb(OLD);
    v_business_id := OLD.business_id;
    v_product_id := OLD.id;
    v_product_name := OLD.name;
    v_action := 'deleted';
  ELSE
    v_old := to_jsonb(OLD);
    v_new := to_jsonb(NEW);
    v_business_id := NEW.business_id;
    v_product_id := NEW.id;
    v_product_name := NEW.name;
    IF OLD.is_active IS DISTINCT FROM NEW.is_active THEN
      v_action := CASE WHEN NEW.is_active THEN 'restored' ELSE 'archived' END;
    ELSIF OLD.stock_quantity IS DISTINCT FROM NEW.stock_quantity THEN
      v_action := 'stock_changed';
    ELSIF OLD.purchase_price IS DISTINCT FROM NEW.purchase_price
       OR OLD.selling_price IS DISTINCT FROM NEW.selling_price THEN
      v_action := 'price_changed';
    ELSE
      v_action := 'updated';
    END IF;
  END IF;

  INSERT INTO public.product_audit_logs (
    business_id, product_id, product_name, action,
    old_values, new_values, actor_id
  ) VALUES (
    v_business_id, v_product_id, v_product_name, v_action,
    v_old, v_new, auth.uid()
  );

  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION private.audit_product_changes() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS products_audit_changes ON public.products;
CREATE TRIGGER products_audit_changes
  AFTER INSERT OR UPDATE OR DELETE ON public.products
  FOR EACH ROW EXECUTE FUNCTION private.audit_product_changes();

CREATE OR REPLACE FUNCTION private.can_manage_product_prices(p_business_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path TO ''
AS $function$
  SELECT EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id = p_business_id
      AND bm.user_id = (SELECT auth.uid())
      AND bm.status = 'active'
      AND bm.role IN ('owner','admin','manager')
  );
$function$;
REVOKE ALL ON FUNCTION private.can_manage_product_prices(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.can_manage_product_prices(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION private.add_product(
  p_business_id uuid, p_name text, p_barcode text, p_sku text,
  p_purchase_price numeric, p_selling_price numeric, p_quantity numeric,
  p_low_stock_threshold numeric, p_unit text DEFAULT 'piece'
)
RETURNS public.products
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE v_product public.products;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF NOT private.can_manage_inventory(p_business_id) THEN RAISE EXCEPTION 'Business access denied'; END IF;
  IF NOT private.can_manage_product_prices(p_business_id)
     AND (coalesce(p_purchase_price,0) <> 0 OR coalesce(p_selling_price,0) <> 0) THEN
    RAISE EXCEPTION 'Only the owner, admin or manager can set product prices';
  END IF;
  IF length(trim(coalesce(p_name,''))) NOT BETWEEN 1 AND 180 THEN RAISE EXCEPTION 'Enter a valid product name'; END IF;
  IF p_purchase_price IS NULL OR p_selling_price IS NULL OR p_quantity IS NULL
     OR p_low_stock_threshold IS NULL OR p_purchase_price < 0 OR p_selling_price < 0
     OR p_quantity < 0 OR p_low_stock_threshold < 0 THEN
    RAISE EXCEPTION 'Prices and stock values cannot be negative';
  END IF;

  PERFORM set_config('medersales.allow_product_insert','on',true);
  PERFORM set_config('medersales.allow_stock_change','on',true);
  PERFORM set_config('medersales.allow_stock_movement','on',true);

  INSERT INTO public.products (
    business_id,name,barcode,sku,purchase_price,selling_price,
    stock_quantity,low_stock_threshold,unit,created_by
  ) VALUES (
    p_business_id,trim(p_name),nullif(trim(coalesce(p_barcode,'')),''),
    nullif(trim(coalesce(p_sku,'')),''),p_purchase_price,p_selling_price,
    p_quantity,p_low_stock_threshold,coalesce(nullif(trim(p_unit),''),'piece'),auth.uid()
  ) RETURNING * INTO v_product;

  IF p_quantity > 0 THEN
    INSERT INTO public.stock_movements (
      business_id,product_id,quantity_delta,movement_type,unit_cost,created_by,note
    ) VALUES (
      p_business_id,v_product.id,p_quantity,'opening',p_purchase_price,auth.uid(),'Opening stock'
    );
  END IF;

  PERFORM set_config('medersales.allow_product_insert','',true);
  PERFORM set_config('medersales.allow_stock_change','',true);
  PERFORM set_config('medersales.allow_stock_movement','',true);
  RETURN v_product;
END;
$function$;

CREATE OR REPLACE FUNCTION private.update_product(
  p_business_id uuid, p_product_id uuid, p_name text, p_barcode text, p_sku text,
  p_purchase_price numeric, p_selling_price numeric, p_low_stock_threshold numeric
)
RETURNS public.products
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_product public.products;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF NOT private.can_manage_inventory(p_business_id) THEN RAISE EXCEPTION 'Business access denied'; END IF;
  IF length(trim(coalesce(p_name,''))) NOT BETWEEN 1 AND 180 THEN RAISE EXCEPTION 'Enter a valid product name'; END IF;
  IF p_purchase_price IS NULL OR p_selling_price IS NULL OR p_low_stock_threshold IS NULL
     OR p_purchase_price < 0 OR p_selling_price < 0 OR p_low_stock_threshold < 0 THEN
    RAISE EXCEPTION 'Prices and stock thresholds cannot be negative';
  END IF;

  SELECT * INTO v_product FROM public.products
  WHERE id=p_product_id AND business_id=p_business_id AND is_active=true
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found'; END IF;

  IF (v_product.purchase_price IS DISTINCT FROM p_purchase_price
      OR v_product.selling_price IS DISTINCT FROM p_selling_price)
     AND NOT private.can_manage_product_prices(p_business_id) THEN
    RAISE EXCEPTION 'Only the owner, admin or manager can change product prices';
  END IF;

  UPDATE public.products
  SET name=trim(p_name),
      barcode=nullif(trim(coalesce(p_barcode,'')),''),
      sku=nullif(trim(coalesce(p_sku,'')),''),
      purchase_price=p_purchase_price,
      selling_price=p_selling_price,
      low_stock_threshold=p_low_stock_threshold,
      updated_at=now()
  WHERE id=p_product_id AND business_id=p_business_id
  RETURNING * INTO v_product;

  RETURN v_product;
END;
$function$;

CREATE OR REPLACE FUNCTION private.set_product_active(
  p_business_id uuid, p_product_id uuid, p_is_active boolean, p_reason text DEFAULT NULL
)
RETURNS public.products
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE v_product public.products;
BEGIN
  IF auth.uid() IS NULL OR NOT private.can_manage_inventory(p_business_id) THEN
    RAISE EXCEPTION 'Business access denied';
  END IF;
  SELECT * INTO v_product FROM public.products
  WHERE id=p_product_id AND business_id=p_business_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found'; END IF;
  IF v_product.is_active IS NOT DISTINCT FROM p_is_active THEN
    RETURN v_product;
  END IF;
  UPDATE public.products
  SET is_active=p_is_active, updated_at=now()
  WHERE id=p_product_id AND business_id=p_business_id
  RETURNING * INTO v_product;
  UPDATE public.product_audit_logs
  SET reason=nullif(trim(coalesce(p_reason,'')),'')
  WHERE id = (
    SELECT id FROM public.product_audit_logs
    WHERE business_id=p_business_id AND product_id=p_product_id
    ORDER BY created_at DESC, id DESC LIMIT 1
  );
  RETURN v_product;
END;
$function$;
REVOKE ALL ON FUNCTION private.set_product_active(uuid,uuid,boolean,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.set_product_active(uuid,uuid,boolean,text) TO authenticated;

CREATE OR REPLACE FUNCTION public.set_product_active(
  p_business_id uuid, p_product_id uuid, p_is_active boolean, p_reason text DEFAULT NULL
)
RETURNS public.products
LANGUAGE sql
SET search_path TO ''
AS $function$
  SELECT private.set_product_active($1,$2,$3,$4);
$function$;
REVOKE ALL ON FUNCTION public.set_product_active(uuid,uuid,boolean,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_product_active(uuid,uuid,boolean,text) TO authenticated;

DROP POLICY IF EXISTS products_delete_member ON public.products;
REVOKE DELETE, UPDATE ON public.products FROM anon, authenticated;
