# MederSales database

The MederSales Supabase project is zzyhwmgslrtcskyqpgcv in eu-west-2.

- Core relational tables and tenant RLS policies were provisioned in the project before migration tracking was established.
- The business workflow migration records atomic business onboarding, product opening-stock, and sale workflows, plus indexes and policy hardening. The inventory adjustment migration records every restock/correction and blocks negative stock. Customer-linked checkout keeps unpaid and partially paid balances attached to the right customer. The sale-payment ledger records partial payments, final settlement, and idempotent retries. The viewer membership role is read-only at the database policy layer.
- Public client access uses only the Supabase publishable key. Never put a service-role key in browser code.
- Every business table must retain RLS. Business data access is scoped through active business_memberships.
