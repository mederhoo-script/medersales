# MederSales database

The MederSales Supabase project is zzyhwmgslrtcskyqpgcv in eu-west-2.

- Core relational tables and tenant RLS policies were provisioned in the project before migration tracking was established.
- The business workflow migration records atomic business onboarding, product opening-stock, and sale workflows, plus indexes and policy hardening. The inventory adjustment migration records every restock/correction and blocks negative stock. Customer-linked checkout keeps unpaid and partially paid balances attached to the right customer. The sale-payment ledger records partial payments, final settlement, and idempotent retries. The viewer membership role is read-only at the database policy layer.
- Public client access uses only the Supabase publishable key. Never put a service-role key in browser code.
- Every business table must retain RLS. Business data access is scoped through active business_memberships.


## Write-path protection

Client roles cannot truncate exposed tables. Stock quantities and accounting ledgers are written through validated RPC functions; direct client inserts/updates are blocked by RLS policies and a stock-update trigger. RPC-only write guards are transaction-local and reset before each function returns. Viewer memberships remain read-only. The database security advisor currently reports no security lints.


Default privileges for future objects created by the `postgres` migration role in `public` now start closed: client roles receive no table/sequence privileges and no function execution until explicitly granted. The platform-owned `supabase_admin` defaults are managed by Supabase and were not modified.


Stock adjustments now carry a client operation ID in the stock movement ledger. The database enforces one movement per business/operation ID, validates retry payloads, and applies each stock delta atomically. The browser outbox preserves operation order and can replay offline sales and stock adjustments safely.


Expense records also use a client operation ID and a unique business-scoped index. The `record_expense` RPC validates and deduplicates retries; direct client inserts are blocked by the expense RLS policy. Sales, stock adjustments and expenses are the supported offline outbox operations.
