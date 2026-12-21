# MederSales

Mobile-first, offline-first business management for small retailers. MederSales is an installable Next.js PWA for provision stores, mini supermarkets and independent retailers.

## Core workflows

- Product inventory with barcode scanning from the camera or a barcode photo, manual SKU entry and product editing.
- Sales checkout with stock deduction, payment status and receipt history.
- Stock adjustments with an auditable movement ledger.
- Expense recording and basic business reporting.
- Mobile navigation and installable PWA shell.

## Offline operation

After the first successful online visit, the app caches its application shell and the active business workspace. Sales, stock adjustments and expenses can be saved to IndexedDB while offline. Each queued operation has a stable client operation ID; the server enforces idempotency so reconnect retries do not create duplicate records.

The outbox syncs when the app reconnects or resumes. Temporary network failures remain queued for retry. Business-rule conflicts remain visible for explicit review instead of being silently discarded. Offline data is scoped to the active business and user.

Background sync is not relied on because browser support—especially on iOS—is inconsistent. Open or resume the app to sync pending work.

## Stack

- Next.js App Router, React, TypeScript
- Supabase Auth, Postgres, Row Level Security and RPC functions
- IndexedDB local outbox and service-worker app-shell caching
- Playwright browser regression tests
- Vercel deployment

## Local development

1. Install dependencies:

   ```bash
   npm ci
   ```

2. Create `.env.local` using `.env.example` and set:
   - `NEXT_PUBLIC_SUPABASE_URL`
   - `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY`

3. Start the app:

   ```bash
   npm run dev
   ```

## Verification

Run the same checks used by GitHub Actions:

```bash
npx tsc --noEmit
npm run build
npx playwright install chromium
npm run test:e2e
npm audit --audit-level=moderate
```

The browser test covers offline sale persistence, stock adjustment persistence, expense persistence, reconnect synchronization, temporary failure retry, and manual conflict handling.

## Database

Apply migrations in `supabase/migrations` in version order. All exposed public tables have RLS enabled. Client roles do not receive TRUNCATE privileges; accounting and stock write paths use validated RPCs. The stock movement and expense ledgers use unique business-scoped client operation IDs for safe retries.

See [supabase/README.md](supabase/README.md) for database design and write-path security notes.
