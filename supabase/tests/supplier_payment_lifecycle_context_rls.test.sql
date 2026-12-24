BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(2);

SELECT extensions.has_table(
  'private',
  'supplier_payment_lifecycle_context',
  'supplier payment lifecycle context exists'
);

SELECT extensions.ok(
  (
    SELECT c.relrowsecurity
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'private'
      AND c.relname = 'supplier_payment_lifecycle_context'
  ),
  'supplier payment lifecycle context has row-level security enabled'
);

SELECT * FROM extensions.finish();
ROLLBACK;
