-- Product photos, brand metadata, and tenant-scoped storage uploads.
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS brand text;

ALTER TABLE public.products
  DROP CONSTRAINT IF EXISTS products_brand_length_check;
ALTER TABLE public.products
  ADD CONSTRAINT products_brand_length_check
  CHECK (brand IS NULL OR length(trim(brand)) <= 80);

ALTER TABLE public.products
  DROP CONSTRAINT IF EXISTS products_category_length_check;
ALTER TABLE public.products
  ADD CONSTRAINT products_category_length_check
  CHECK (category IS NULL OR length(trim(category)) <= 80);

GRANT SELECT (brand) ON public.products TO authenticated;

INSERT INTO storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
VALUES (
  'product-images',
  'product-images',
  true,
  5242880,
  ARRAY['image/jpeg','image/png','image/webp','image/avif']::text[]
)
ON CONFLICT (id) DO UPDATE
SET public = true,
    file_size_limit = 5242880,
    allowed_mime_types = ARRAY['image/jpeg','image/png','image/webp','image/avif']::text[];

DROP POLICY IF EXISTS product_images_upload_by_inventory_managers ON storage.objects;
CREATE POLICY product_images_upload_by_inventory_managers
ON storage.objects FOR INSERT TO authenticated
WITH CHECK (
  bucket_id = 'product-images'
  AND CASE
    WHEN name ~ '^[0-9a-fA-F-]{36}/[A-Za-z0-9._-]+$'
    THEN private.can_manage_inventory((storage.foldername(name))[1]::uuid)
    ELSE false
  END
);

DROP POLICY IF EXISTS product_images_update_by_inventory_managers ON storage.objects;
CREATE POLICY product_images_update_by_inventory_managers
ON storage.objects FOR UPDATE TO authenticated
USING (
  bucket_id = 'product-images'
  AND CASE
    WHEN name ~ '^[0-9a-fA-F-]{36}/[A-Za-z0-9._-]+$'
    THEN private.can_manage_inventory((storage.foldername(name))[1]::uuid)
    ELSE false
  END
)
WITH CHECK (
  bucket_id = 'product-images'
  AND CASE
    WHEN name ~ '^[0-9a-fA-F-]{36}/[A-Za-z0-9._-]+$'
    THEN private.can_manage_inventory((storage.foldername(name))[1]::uuid)
    ELSE false
  END
);

DROP POLICY IF EXISTS product_images_delete_by_inventory_managers ON storage.objects;
CREATE POLICY product_images_delete_by_inventory_managers
ON storage.objects FOR DELETE TO authenticated
USING (
  bucket_id = 'product-images'
  AND CASE
    WHEN name ~ '^[0-9a-fA-F-]{36}/[A-Za-z0-9._-]+$'
    THEN private.can_manage_inventory((storage.foldername(name))[1]::uuid)
    ELSE false
  END
);

CREATE OR REPLACE VIEW public.products_catalog
WITH (security_invoker = true, security_barrier = true)
AS
SELECT
  p.id,
  p.business_id,
  p.name,
  p.barcode,
  p.sku,
  p.category,
  p.brand,
  p.image_url,
  private.product_cost_for_member(p.business_id,p.id) AS purchase_price,
  p.selling_price,
  p.stock_quantity,
  p.low_stock_threshold,
  p.unit,
  p.is_active
FROM public.products p
WHERE private.is_business_member(p.business_id);

CREATE OR REPLACE FUNCTION private.set_product_metadata(
  p_business_id uuid,
  p_product_id uuid,
  p_category text,
  p_brand text,
  p_image_path text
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
  p_image_path text
)
RETURNS void
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$ SELECT private.set_product_metadata($1,$2,$3,$4,$5); $$;

REVOKE ALL ON FUNCTION private.set_product_metadata(uuid,uuid,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.set_product_metadata(uuid,uuid,text,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.set_product_metadata(uuid,uuid,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_product_metadata(uuid,uuid,text,text,text) TO authenticated;

NOTIFY pgrst, 'reload schema';
