# MederSales AI product photo workflows

## Product stocking

The owner or an inventory-authorized worker can attach a product photo while creating a product and choose **Fill product details with AI**. The image model proposes a product name, brand, category, unit, and barcode only when visible. The user must review the suggestions. Purchase price, selling price, opening quantity, and stock thresholds remain manual inputs.

## Product matching at checkout

A salesperson or cashier can attach a product photo in the sale dialog. The server reads only the active products belonging to the authenticated business, sends a compact catalogue to the image model, and validates every returned product ID against that catalogue. The UI displays possible matches; the worker must confirm one before it enters the cart. The AI endpoint never records a sale or changes stock.

## Security and configuration

- The API route validates the Supabase user and active business membership.
- Stocking and checkout use different role allowlists.
- Requests are limited to 4 MB and JPG, PNG, WebP, or AVIF images.
- The default model is the team virtual model `vmc/medersales-product-photo`, backed by `deepseek/deepseek-v4.1-flash-1214`. Its routing requires zero-data-retention providers and disallows prompt training. Override it with `MEDERSALES_AI_MODEL` only when an approved alternative is configured.
- On Vercel, enable OIDC tokens for the project so the function receives the request-scoped `x-vercel-oidc-token` header. Alternatively, set `AI_GATEWAY_API_KEY` in the server environment.
- For local development, set `AI_GATEWAY_API_KEY` or `VERCEL_OIDC_TOKEN` in the local server environment.
- Product photos sent for recognition are processed by Vercel AI Gateway. The recognition endpoint does not persist the uploaded image; a product image is uploaded to the store's product-image bucket only when the user saves the product.
- Usage is recorded in an internal audit table. Each user is limited to 10 image requests per minute and 100 per day per store; requests are counted even when the model fails.
- AI output is a suggestion, never a trusted instruction. Prices, quantities, stock movements, and sales remain under the normal MederSales validation and confirmation flows.
