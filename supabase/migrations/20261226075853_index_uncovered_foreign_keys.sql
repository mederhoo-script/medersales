CREATE INDEX IF NOT EXISTS business_invitations_accepted_by_idx
  ON public.business_invitations(accepted_by);
CREATE INDEX IF NOT EXISTS business_invitations_invited_by_idx
  ON public.business_invitations(invited_by);
CREATE INDEX IF NOT EXISTS sale_refund_items_business_product_idx
  ON public.sale_refund_items(business_id,product_id);
CREATE INDEX IF NOT EXISTS sale_refund_items_sale_item_idx
  ON public.sale_refund_items(sale_item_id);
CREATE INDEX IF NOT EXISTS sale_refunds_business_sale_idx
  ON public.sale_refunds(business_id,sale_id);
CREATE INDEX IF NOT EXISTS sale_refunds_created_by_idx
  ON public.sale_refunds(created_by);
