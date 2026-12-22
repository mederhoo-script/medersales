-- Validate product units and allow managers to update a product's unit.
ALTER TABLE public.products
  DROP CONSTRAINT IF EXISTS products_unit_length_check;
ALTER TABLE public.products
  ADD CONSTRAINT products_unit_length_check
  CHECK (length(trim(unit)) BETWEEN 1 AND 20);

DROP FUNCTION IF EXISTS public.set_product_metadata(uuid,uuid,text,text,text);
DROP FUNCTION IF EXISTS private.set_product_metadata(uuid,uuid,text,text,text);

CREATE OR REPLACE FUNCTION private.set_product_metadata(
  p_business_id uuid,
  p_product_id uuid,
  p_category text,
  p_brand text,
  p_image_path text,
  p_unit text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF auth.uid() IS NULL OR NOT private.can_manage_inventory(p_business_id) THEN
    RAISE EXCEPTION 'Business access denied';
  END IF;
  IF length(trim(coalesce(p_category,''))) > 80 OR length(trim(coalesce(p_brand,''))) > 80 THEN
    RAISE EXCEPTION 'Category and brand must be 80 characters or fewer';
  END IF;
  IF p_unit IS NULL OR length(trim(p_unit)) NOT BETWEEN 1 AND 20 THEN
    RAISE EXCEPTION 'Enter a valid product unit';
  END IF;
  IF p_image_path IS NOT NULL THEN
    IF p_image_path !~ ('^'||p_business_id::text||'/[A-Za-z0-9._-]+$') THEN
      RAISE EXCEPTION 'Invalid product image path';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM storage.objects o
      WHERE o.bucket_id='product-images' AND o.name=p_image_path
    ) THEN
      RAISE EXCEPTION 'Product image upload was not found';
    END IF;
  END IF;

  UPDATE public.products
  SET category=nullif(trim(coalesce(p_category,'')),''),
      brand=nullif(trim(coalesce(p_brand,'')),''),
      image_url=p_image_path,
      unit=trim(p_unit),
      updated_at=now()
  WHERE id=p_product_id AND business_id=p_business_id AND is_active=true;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Product not found';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.set_product_metadata(
  p_business_id uuid,
  p_product_id uuid,
  p_category text,
  p_brand text,
  p_image_path text,
  p_unit text
)
RETURNS void
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$ SELECT private.set_product_metadata($1,$2,$3,$4,$5,$6); $$;

REVOKE ALL ON FUNCTION private.set_product_metadata(uuid,uuid,text,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.set_product_metadata(uuid,uuid,text,text,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.set_product_metadata(uuid,uuid,text,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_product_metadata(uuid,uuid,text,text,text,text) TO authenticated;

NOTIFY pgrst, 'reload schema';
