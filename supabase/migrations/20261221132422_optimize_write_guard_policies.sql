ALTER POLICY "products_insert_member" ON public.products
WITH CHECK (
  private.can_write_business(business_id)
  AND (select current_setting('medersales.allow_product_insert', true)) = 'on'
);
ALTER POLICY "stock_movements_insert_member" ON public.stock_movements
WITH CHECK (
  private.can_write_business(business_id)
  AND (select current_setting('medersales.allow_stock_movement', true)) = 'on'
);
ALTER POLICY "sale_items_insert_member" ON public.sale_items
WITH CHECK (
  private.can_write_business(business_id)
  AND (select current_setting('medersales.allow_sale_write', true)) = 'on'
);
ALTER POLICY "sales_insert_member" ON public.sales
WITH CHECK (
  private.can_write_business(business_id)
  AND (select current_setting('medersales.allow_sale_write', true)) = 'on'
);
ALTER POLICY "sales_update_member" ON public.sales
USING (
  private.can_write_business(business_id)
  AND (
    (select current_setting('medersales.allow_sale_write', true)) = 'on'
    OR (select current_setting('medersales.allow_sale_payment', true)) = 'on'
  )
)
WITH CHECK (
  private.can_write_business(business_id)
  AND (
    (select current_setting('medersales.allow_sale_write', true)) = 'on'
    OR (select current_setting('medersales.allow_sale_payment', true)) = 'on'
  )
);
ALTER POLICY "sale_payments_insert_member" ON public.sale_payments
WITH CHECK (
  private.can_write_business(business_id)
  AND received_by = (select auth.uid())
  AND (select current_setting('medersales.allow_sale_payment', true)) = 'on'
);
