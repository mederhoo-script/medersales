# MederSales AI product photo workflows

## Product stocking

The owner or an inventory-authorized worker can attach a product photo while creating a product and choose **Fill product details with AI**. The image model proposes a product name, brand, category, unit, variant and barcode only when visible. The user must review the suggestions. Purchase price, selling price, opening quantity and stock thresholds remain manual inputs.

## Product matching at checkout

A salesperson or cashier can attach a product photo in the sale dialog. The server reads only the active products belonging to the authenticated business, sends a compact catalogue to the image model, and validates every returned product ID against that catalogue. The UI displays possible matches; the worker must confirm one before it enters the cart. The AI endpoint never records a sale or changes stock.

## AI provider and cost

- Product-photo recognition uses the hosted Gemini Developer API directly. MederSales does not host an AI model or use Vercel AI Gateway for this workflow.
- Configure `GEMINI_API_KEY` as a server-only Vercel environment variable. Create a key in [Google AI Studio](https://aistudio.google.com/app/apikey).
- The default model is `gemini-3.8-flash`; override it with `GEMINI_MODEL` if Google changes model availability or you choose another image-capable model.
- The Gemini API has a free tier for eligible projects/models, with project-specific request/token quotas. Free access is not guaranteed for every account, and exceeding the free tier can require paid billing. MederSales does not automatically switch to a paid provider.
- If Gemini returns a quota or eligibility error, recognition fails safely and staff can continue manual entry. No paid fallback is invoked.
- AI usage is recorded in an internal audit table, but there are no MederSales per-user or per-store daily/minute request caps. Provider-side limits still apply.
- Product photos are sent to Google for recognition. The recognition endpoint does not persist the uploaded image; a product image is uploaded to the store's product-image bucket only when the user saves the product.

## Security and behavior

- The API route validates the Supabase user and active business membership.
- Stocking and checkout use different role allowlists.
- Requests are limited to 4 MB and JPG, PNG, WebP, or AVIF images.
- AI output is a suggestion, never a trusted instruction. Prices, quantities, stock movements and sales remain under normal MederSales validation and confirmation flows.
- Checkout matching is restricted to the selected store's active catalogue. Product stocking suggestions may describe products that are not already in that catalogue.
